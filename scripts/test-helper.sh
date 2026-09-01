#!/bin/bash
# 只編純函式那一層。main.swift 有頂層程式碼(開 socket、進迴圈),
# 排除它之後其餘檔案照樣編得過 —— 2026-09-02 實測。
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
SRC=$(ls Sources/Helper/*.swift | grep -v '/main\.swift$')
swiftc $SRC Tests/Helper/main.swift -o build/helper-tests
build/helper-tests
