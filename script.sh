#!/usr/bin/env bash

set -u

echo '::group:: Installing shellcheck ... https://github.com/koalaman/shellcheck'
TEMP_PATH="$(mktemp -d)" || exit
cd "${TEMP_PATH}" || exit
mkdir bin || exit

WINDOWS_TARGET=zip

# Get system architecture
ARCH=$(uname -m)
if [[ "${ARCH}" == "arm64" || "${ARCH}" == "aarch64" ]]; then
  CPU_ARCH="aarch64"
else
  CPU_ARCH="x86_64"
fi

# Set targets based on OS and architecture
if [[ $(uname -s) == "Linux" ]]; then
  LINUX_TARGET="linux.${CPU_ARCH}.tar.xz"
  curl -fsSL "https://github.com/koalaman/shellcheck/releases/download/v${SHELLCHECK_VERSION}/shellcheck-v${SHELLCHECK_VERSION}.${LINUX_TARGET}" -o shellcheck.tar.xz || exit
  tar -xJf shellcheck.tar.xz || exit
  cp "shellcheck-v$SHELLCHECK_VERSION/shellcheck" ./bin || exit
elif [[ $(uname -s) == "Darwin" ]]; then
  MACOS_TARGET="darwin.${CPU_ARCH}.tar.xz"
  curl -fsSL "https://github.com/koalaman/shellcheck/releases/download/v${SHELLCHECK_VERSION}/shellcheck-v${SHELLCHECK_VERSION}.${MACOS_TARGET}" -o shellcheck.tar.xz || exit
  tar -xJf shellcheck.tar.xz || exit
  cp "shellcheck-v$SHELLCHECK_VERSION/shellcheck" ./bin || exit
else
  # Use bsdtar bundled with Windows because unzip is not always available in Git for Windows,
  # and GNU tar in Git Bash can't extract zip files.
  # https://github.com/git-for-windows/git/issues/6585
  WINDOWS_TAR="$(cygpath -u "${SYSTEMROOT}")/System32/tar.exe"
  curl -fsSL "https://github.com/koalaman/shellcheck/releases/download/v${SHELLCHECK_VERSION}/shellcheck-v${SHELLCHECK_VERSION}.${WINDOWS_TARGET}" -o shellcheck.zip || exit
  "${WINDOWS_TAR}" -xf shellcheck.zip || exit
  cp "shellcheck.exe" ./bin || exit
fi

PATH="${TEMP_PATH}/bin:$PATH"
shellcheck --version || exit
echo '::endgroup::'

cd "${GITHUB_WORKSPACE}" || exit

export REVIEWDOG_GITHUB_API_TOKEN="${INPUT_GITHUB_TOKEN}"

paths=()
while read -r pattern; do
    [[ -n ${pattern} ]] && paths+=("${pattern}")
done <<< "${INPUT_PATH:-.}"

names=()
if [[ "${INPUT_PATTERN:-*}" != '*' ]]; then
    while read -r pattern; do
        [[ -n ${pattern} ]] && names+=(-o -name "${pattern}")
    done <<< "${INPUT_PATTERN}"
    (( ${#names[@]} )) && { names[0]='('; names+=(')'); }
fi

excludes=()
while read -r pattern; do
    [[ -n ${pattern} ]] && excludes+=(-not -path "${pattern}")
done <<< "${INPUT_EXCLUDE:-}"

# Collect matches NUL-separated so that paths containing whitespace survive
files=()

# Match all files matching the pattern
while IFS= read -r -d '' file; do
    files+=("${file}")
done < <(find "${paths[@]}" "${excludes[@]}" -type f "${names[@]}" -print0)

# Match all files with a shebang (e.g. "#!/usr/bin/env zsh" or even "#!bash") in the first line of a file
# Ignore files which match "$pattern" in order to avoid duplicates
if [ "${INPUT_CHECK_ALL_FILES_WITH_SHEBANGS}" = "true" ]; then
  while IFS= read -r -d '' file; do
      files+=("${file}")
  done < <(find "${paths[@]}" "${excludes[@]}" -not "${names[@]}" -type f -print0 \
    | xargs -0 awk 'FNR==1 && /^#!.*sh/ { printf "%s%c", FILENAME, 0 }')
fi

# Exit early if no files have been found
if [ ${#files[@]} -eq 0 ]; then
  echo "No matching files found to check."
  exit 0
fi

echo '::group:: Running shellcheck ...'
if [ "${INPUT_REPORTER}" = 'github-pr-review' ]; then
  # erroformat: https://git.io/JeGMU
  # shellcheck disable=SC2086
  shellcheck -f json  ${INPUT_SHELLCHECK_FLAGS:-'--external-sources'} "${files[@]}" \
    | jq -r '.[] | "\(.file):\(.line):\(.column):\(.level):\(.message) [SC\(.code)](https://github.com/koalaman/shellcheck/wiki/SC\(.code))"' \
    | reviewdog \
        -efm="%f:%l:%c:%t%*[^:]:%m" \
        -name="shellcheck" \
        -reporter=github-pr-review \
        -filter-mode="${INPUT_FILTER_MODE}" \
        -fail-level="${INPUT_FAIL_LEVEL}" \
        -fail-on-error="${INPUT_FAIL_ON_ERROR}" \
        -level="${INPUT_LEVEL}" \
        ${INPUT_REVIEWDOG_FLAGS}
  EXIT_CODE=$?
else
  # github-pr-check,github-check (GitHub Check API) doesn't support markdown annotation.
  # shellcheck disable=SC2086
  shellcheck -f checkstyle ${INPUT_SHELLCHECK_FLAGS:-'--external-sources'} "${files[@]}" \
    | reviewdog \
        -f="checkstyle" \
        -name="shellcheck" \
        -reporter="${INPUT_REPORTER:-github-pr-check}" \
        -filter-mode="${INPUT_FILTER_MODE}" \
        -fail-level="${INPUT_FAIL_LEVEL}" \
        -fail-on-error="${INPUT_FAIL_ON_ERROR}" \
        -level="${INPUT_LEVEL}" \
        ${INPUT_REVIEWDOG_FLAGS}
  EXIT_CODE=$?
fi
echo '::endgroup::'

echo '::group:: Running shellcheck (suggestion) ...'
# -reporter must be github-pr-review for the suggestion feature.
# shellcheck disable=SC2086
shellcheck -f diff "${files[@]}" \
  | reviewdog \
      -name="shellcheck (suggestion)" \
      -f=diff \
      -f.diff.strip=1 \
      -reporter="github-pr-review" \
      -filter-mode="${INPUT_FILTER_MODE}" \
      -fail-level="${INPUT_FAIL_LEVEL}" \
      -fail-on-error="${INPUT_FAIL_ON_ERROR}" \
      ${INPUT_REVIEWDOG_FLAGS}
EXIT_CODE_SUGGESTION=$?
echo '::endgroup::'

if [ "${EXIT_CODE}" -ne 0 ] || [ "${EXIT_CODE_SUGGESTION}" -ne 0 ]; then
  exit $((EXIT_CODE + EXIT_CODE_SUGGESTION))
fi
