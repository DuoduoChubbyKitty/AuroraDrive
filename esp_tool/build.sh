#!/bin/bash
# 构建 ESP 读取与发布工具（两者共用 esp_protocol.h / esp_projection.h）
set -euo pipefail
cd "$(dirname "$0")"
CXXFLAGS=(-O2 -std=c++17 -Wall -Wextra)
clang++ "${CXXFLAGS[@]}" -o esp_read esp_read.cpp
clang++ "${CXXFLAGS[@]}" -o esp_publish esp_publish.cpp
echo "构建完成: $(pwd)/esp_read"
echo "构建完成: $(pwd)/esp_publish"
