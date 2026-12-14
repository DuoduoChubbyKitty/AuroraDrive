# macOS 插件包 manifest 的 entry 改写（`cmake -P` 脚本，构建期由 POST_BUILD 调用）。
#
# 【为什么需要这一步】插件源码目录里的 manifest.json 与 Windows 构建图共用，entry
# 写死为 "plugin.dll"。macOS 上同一个插件编出来是 plugin.dylib；宿主
# （PluginCatalog::DiscoverPluginCatalog → OpenConfinedPluginPackageFile）是按
# manifest 声明的文件名去包目录里打开入口文件的，声明名与实际文件不一致时整个包被
# 判为 InvalidPackage（issues: package-*）——表现为"dylib 明明在目录里，插件却不出现在
# 目录列表"。源码 manifest 不能直接改成 .dylib，Windows 图仍然需要 .dll，所以只在
# macOS 打包阶段生成一份只改 entry 的副本。
#
# 【为什么用正则只替换 entry 的值】manifest 其余字段（id、version、本地化文本）必须
# 原样保留；CMake 的 string(JSON) 只能取值不能原地写回，重新序列化会改动整个文件格
# 式。模式锚定 "entry" 这个键，避免误伤正文里出现的同名字符串。
#
# 输入（由调用方 -D 传入）：
#   ANOMALY_MANIFEST_SOURCE       —— 源码目录里的 manifest.json
#   ANOMALY_MANIFEST_DESTINATION  —— 包目录里要写入的 manifest.json
file(READ "${ANOMALY_MANIFEST_SOURCE}" anomaly_manifest_text)
string(REGEX REPLACE
    "(\"entry\"[ \t\r\n]*:[ \t\r\n]*)\"[^\"]*\""
    "\\1\"plugin.dylib\"" anomaly_manifest_text "${anomaly_manifest_text}")
# 改写失败必须让构建失败：静默产出一个 entry 仍是 .dll 的包，只会在运行期变成难查的
# "插件加载不上"，比构建期报错贵得多。
if(NOT anomaly_manifest_text MATCHES "\"entry\"[ \t\r\n]*:[ \t\r\n]*\"plugin\\.dylib\"")
    message(FATAL_ERROR
        "插件 manifest 改写失败：${ANOMALY_MANIFEST_SOURCE} 中没有可替换的 entry 字段")
endif()
file(WRITE "${ANOMALY_MANIFEST_DESTINATION}" "${anomaly_manifest_text}")