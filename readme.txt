Depot - Debian 开发机的系统依赖清单
====================================

Depot 填补的缺口
----------------

在开发机上编译或安装软件时，经常需要临时安装一批依赖库。用 apt
install 直接安装这些库时，它们会被标记为手动安装；如果改用 apt-mark
auto，autoremove 又可能删掉仍然需要的库。时间一长，系统里会积累一批
没人使用、却仍处于手动安装状态的库包。

Debian 和 Ubuntu 已经有两个可靠的工具：

* equivs-build 能把一份控制文件打成只声明依赖的元包。
* mk-build-deps 能从 debian/control 生成构建依赖元包，并处理 :native、
  构建 profile、架构限制、Build-Conflicts 和 build-essential。

但它们都没有提供项目级的清单编辑体验。equivs-control 只生成模板，
之后仍然要手写 Depends；mk-build-deps 只覆盖构建依赖，而且要求一份
带 Source 字段的 debian/control。为每个项目写完整的 Debian 源码包
又太重。

Depot 把 equivs-build 和 mk-build-deps 包成一个 Cargo 风格的命令行
工具。它维护一份 Depot.toml，记录运行时依赖和构建依赖，按需生成
对应的元包，把依赖表达式解析、:native 处理、构建 profile 归约和
.deb 打包交给这两个 Debian 工具完成。安装生成的元包后，假包本身是
手动安装的包，由它新安装的依赖会被 apt 标记为自动安装；不再需要时
删除假包并执行 apt autoremove，就可以清理掉这些依赖。

安装
----

    sudo apt install --no-install-recommends equivs devscripts \
        libdpkg-perl libtoml-tiny-perl

equivs 提供 equivs-build，devscripts 提供 mk-build-deps。
libdpkg-perl 提供 Dpkg::Deps、Dpkg::Control 和 Dpkg::IPC。
libtoml-tiny-perl 提供 TOML 解析和序列化。

把 depot.pl 放到 PATH：

    sudo cp depot.pl /usr/local/bin/depot
    sudo chmod 755 /usr/local/bin/depot

运行测试还需要 libcapture-tiny-perl：

    sudo apt install libcapture-tiny-perl
    prove t/

快速开始
--------

    depot new myproject
    cd myproject
    depot add libfoo 'libbar (>= 1.2)'
    depot add --build libfoo-dev cmake

    depot tree
    depot build
    depot build --build-deps

    sudo apt install ./dist/myproject-deps.deb
    sudo apt install ./dist/myproject-build-deps.deb

不需要这些依赖时，删除对应的假包并执行 apt autoremove：

    sudo apt remove myproject-deps myproject-build-deps
    sudo apt autoremove

也可以在当前项目里初始化：

    depot init
    depot add libfoo

`depot install` 会构建并安装元包；加 `--build-deps` 只处理构建依赖元包，
加 `--all` 同时处理两个元包。`depot check` 在临时目录构建并预演安装。
其余命令和选项见 `depot --help` 与 `depot help <command>`。

清单
----

Depot.toml 使用 TOML：

    dependencies = [
      "libfoo",
      "libbar (>= 1.2)",
    ]

    build-dependencies = [
      "libfoo-dev",
      "cmake",
    ]

    [package]
    name = "myproject"
    version = "1.0"

一行一个依赖表达式。depot add 追加条目，depot remove 删除条目。
对于单个包名或带版本约束的单包条目，depot 可以按包名匹配：再次 add
同名包会替换旧条目，remove 也可以按包名删除。含备选、架构限定、
架构限制、构建 profile（如 `<!nocheck>`）或 `:native` 的表达式按
完整表达式匹配。

a | b 和版本约束在两类依赖中都可用；架构限制、构建 profile 和
:native 只允许出现在 build-dependencies 中。Depot 按添加顺序保存
表达式，把每个条目交给 equivs-build 或 mk-build-deps 处理。

TOML 的顶层键必须出现在 [package] 之前，所以依赖数组放在文件开头。
depot 自动维护这个顺序。清单默认从当前目录向上查找；也可以用
-p/--manifest-path 指定路径。

局限
----

* 生成任何元包都需要 equivs、libdpkg-perl 和 libtoml-tiny-perl；
  生成构建依赖元包还需要 devscripts 提供的 mk-build-deps。
* 不提供版本锁。清单记录依赖表达式，不记录解析后的版本。需要固定版本
  时写 'libfoo (= 1.2.3)'。
* 不解析传递依赖。depot tree 只显示直接依赖；要递归图可以用 apt-rdepends。
* 不管理 Build-Depends-Indep、Build-Conflicts 等字段。需要这些字段时，
  直接用 mk-build-deps 或 equivs。
* Depot 面向开发机本地依赖配置，运行时元包和构建依赖元包都是本地假包，
  不适合上传到仓库。

许可证
------

GPL-3.0，见 LICENSE。
