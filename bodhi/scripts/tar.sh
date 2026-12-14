```bash
#!/bin/bash
set -ex

# Resolve deepseek-harness root directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
PARENT_DIR="$(dirname "${HARNESS_DIR}")"

# Generate tar.gz in the parent directory
tar -czvf "${PARENT_DIR}/deepseek-harness.tar.gz" \
  --exclude='*/node_modules' \
  --exclude='node_modules' \
  --exclude='*/.dsh-build' \
  --exclude='.dsh-build' \
  --exclude='*/dist' \
  --exclude='dist' \
  -C "${PARENT_DIR}" "$(basename "${HARNESS_DIR}")"
