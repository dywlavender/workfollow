workfollow_python_supported() {
  "$1" -c 'import sys; sys.exit(not ((3, 12) <= sys.version_info[:2] < (3, 15)))' >/dev/null 2>&1
}

workfollow_find_python() {
  local candidate
  if [ -n "${WORKFOLLOW_PYTHON:-}" ]; then
    workfollow_python_supported "$WORKFOLLOW_PYTHON" || return 1
    printf '%s\n' "$WORKFOLLOW_PYTHON"
    return
  fi

  for candidate in python3 python3.14 python3.13 python3.12; do
    if workfollow_python_supported "$candidate"; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  return 1
}
