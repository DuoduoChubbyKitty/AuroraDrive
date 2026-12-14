#!/bin/bash
# 构建 ESP 读取工具
set -euo pipefail
cd "$(dirname "$0")"
clang++ -O2 -std=c++17 -o esp_read esp_read.cpp
echo "构建完成: $(pwd)/esp_read"
