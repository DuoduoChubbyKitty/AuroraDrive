# Third-party sources

本目录存放 macOS 构建图（`cmake/anomaly_macos.cmake`）所需的 vendored 依赖源码。
仓库不使用子模块或包管理器，干净检出后必须能直接构建，因此这些源码随仓库提交。

| 目录 | 版本 | 上游 | SHA256 |
| --- | --- | --- | --- |
| blake3 | 1.3.1 | https://github.com/BLAKE3-team/BLAKE3/archive/refs/tags/1.3.1.zip | 7a417e3571cde3199cb709d4f732709172ceb35f1ff740e4564faf72a79330c4 |
| nlohmann | 3.11.3 | https://github.com/nlohmann/json/releases/download/v3.11.3/json.tar.xz | d6c65aca6b1ed68e7a182f4757257b107ae403032760ed6ef121c9d55e81757d |
| json-schema-validator | 2.3.0 | https://github.com/pboettch/json-schema-validator/archive/refs/tags/2.3.0.tar.gz | 2c00b50023c7d557cdaa71c0777f5bcff996c4efd7a539e58beaa4219fa2a5e1 |
| miniz | 3.0.2 | https://github.com/richgel999/miniz/releases/download/3.0.2/miniz-3.0.2.zip | ada38db0b703a56d3dd6d57bf84a9c5d664921d870d8fea4db153979fb5332c5 |

SHA256 与根 `CMakeLists.txt` 中 FetchContent 声明保持一致。
各依赖的许可证文本位于 `third_party/licenses/`。
