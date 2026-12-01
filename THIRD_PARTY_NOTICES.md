# 第三方组件

Mixime 本身以 [GPL-3.0](LICENSE) 发布。编译好的 `Mixime.app` 里带了下面这些组件，它们各自的许可证全文在
`Mixime.app/Contents/Resources/licenses/` 里（编译时由 `ime/tools/bundle_libs.py` 和 `ime/build.sh` 复制进去），
具体版本见同一目录下的 `versions.txt`。

## 词库

| 组件 | 许可证 | 来源 |
|---|---|---|
| 雾凇拼音（rime-ice），含词典、方案和 lua 脚本 | GPL-3.0 | https://github.com/iDvel/rime-ice |

App 里带的是雾凇拼音的源文件（`Contents/SharedSupport/rime-ice`）和用它编译好的词典（同目录下 `build/`）。

## Rime 引擎和插件

| 组件 | 许可证 | 来源 |
|---|---|---|
| librime | BSD-3-Clause | https://github.com/rime/librime |
| librime-lua | BSD-3-Clause | https://github.com/hchunhui/librime-lua |
| librime-octagram | BSD-3-Clause | https://github.com/lotem/librime-octagram |
| librime-predict | BSD-3-Clause | https://github.com/rime/librime-predict |
| librime-proto | BSD-3-Clause | https://github.com/lotem/librime-proto |

## librime 的依赖库（来自 Homebrew）

| 组件 | 许可证 | 来源 |
|---|---|---|
| Cap'n Proto（libcapnp、libkj） | MIT | https://capnproto.org |
| gflags | BSD-3-Clause | https://github.com/gflags/gflags |
| glog | BSD-3-Clause | https://github.com/google/glog |
| LevelDB | BSD-3-Clause | https://github.com/google/leveldb |
| Lua | MIT | https://www.lua.org |
| marisa-trie | BSD-2-Clause 或 LGPL-2.1+（双许可，这里按 BSD-2-Clause 使用） | https://github.com/s-yata/marisa-trie |
| OpenCC | Apache-2.0 | https://github.com/BYVoid/OpenCC |
| Snappy | BSD-3-Clause | https://github.com/google/snappy |
| yaml-cpp | MIT | https://github.com/jbeder/yaml-cpp |

## 系统组件

InputMethodKit、NaturalLanguage、Security、SQLite 等来自 macOS 本身，不随 App 分发。
英文单词检查用的是系统自带的 `/usr/share/dict/words`。

## 致谢

- [Rime](https://rime.im) 和[鼠须管 Squirrel](https://github.com/rime/squirrel)：输入法引擎和 macOS 前端的参考
- [雾凇拼音](https://github.com/iDvel/rime-ice)：词库和方案
