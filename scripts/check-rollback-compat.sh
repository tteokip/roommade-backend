#!/usr/bin/env bash
# 롤백 호환성 검사: 이전 버전(BASE)의 코드와 테스트를 새 마이그레이션(HEAD)이 적용된 DB에서 실행한다.
#
# deploy.sh의 롤백은 WAR만 되돌리고 DB 스키마는 그대로 두므로, 이 검사가 실패하면 롤백으로 복구할 수 없다.
# 한계: BASE의 테스트가 실행하는 쿼리만 검증한다.
#
# 사용법: DB_JDBC_URL/DB_USERNAME/DB_PASSWORD에 '빈 DB'를 지정하고
#   bash scripts/check-rollback-compat.sh [BASE] [HEAD]   (기본값: origin/main HEAD)

set -euo pipefail

BASE="${1:-origin/main}"
HEAD_REF="${2:-HEAD}"
MIGRATION_DIR="src/main/resources/db/migration"

fail() {
    echo "롤백 호환성 검사 실패: $*" >&2
    exit 1
}

cd "$(git rev-parse --show-toplevel)"

# 비교 대상을 찾지 못하면 '변경 없음'으로 통과하지 않고 실패한다.
git rev-parse --verify --quiet "${BASE}^{commit}" >/dev/null || fail "BASE를 찾을 수 없습니다: ${BASE}"
git rev-parse --verify --quiet "${HEAD_REF}^{commit}" >/dev/null || fail "HEAD를 찾을 수 없습니다: ${HEAD_REF}"

changes="$(git diff --name-status --no-renames "${BASE}" "${HEAD_REF}" -- "${MIGRATION_DIR}/*.sql")"
if [[ -z "${changes}" ]]; then
    echo "마이그레이션 변경이 없어 검사를 건너뜁니다."
    exit 0
fi
echo "변경된 마이그레이션:"
echo "${changes}"

# 이미 배포된 마이그레이션을 고치거나 지우면 Flyway 검증에서 앱이 뜨지 않는다.
if grep -qv '^A' <<<"${changes}"; then
    fail "${BASE}에 있는 마이그레이션은 수정하거나 삭제할 수 없습니다."
fi

# 새 버전이 기존 최대 버전 이하면, 적용 후 이전 WAR가 Flyway 검증에서 막힌다.
version_of() { sed -nE 's|^.*/V([0-9]+)__[^/]*\.sql$|\1|p'; }
base_max="$(git ls-tree -r --name-only "${BASE}" -- "${MIGRATION_DIR}" | version_of | sort -n | tail -n 1)"
while read -r version; do
    (( 10#${version} > 10#${base_max:-0} )) ||
        fail "V${version}은 ${BASE}의 최대 버전 V${base_max}보다 커야 합니다."
done < <(cut -f2 <<<"${changes}" | version_of)

work_dir="$(mktemp -d)"
trap 'rm -rf "${work_dir}"' EXIT

# 이전 버전 코드 + 새 버전 마이그레이션
git archive "${BASE}" | tar -x -C "${work_dir}"
rm -rf "${work_dir:?}/${MIGRATION_DIR}"
git archive "${HEAD_REF}" "${MIGRATION_DIR}" | tar -x -C "${work_dir}"

echo "${BASE}의 테스트를 새 스키마에서 실행합니다."
if ! (cd "${work_dir}" && bash ./gradlew test --no-daemon); then
    fail "이전 버전이 새 스키마에서 동작하지 않습니다. 컬럼 삭제/이름 변경은 코드 배포 후 별도 릴리스로 나누세요."
fi
echo "롤백 호환성 검사 통과"
