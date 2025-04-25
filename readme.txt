Depot - Debian 依赖管理工具
===========================

简介
----

Depot 是一个简单的 Perl 工具，用于管理 Debian/Ubuntu 系统上的软件包依赖关系。它可以创建和管理元包（metapackage），简化多依赖项目的部署流程。

功能
----

* 创建新的 debian/control 文件
* 添加/删除运行时依赖
* 添加/删除构建时依赖
* 列出当前所有依赖
* 生成元包(.deb文件)

安装
----

安装必要的Perl模块：

    sudo apt install libdpkg-perl equivs

安装程序：

    sudo cp depot.pl /usr/local/bin/depot

使用示例
--------

创建新的 debian/control 文件，myproject 改为项目的名字：

    depot new myproject

添加运行时依赖：

    depot add libffmpeg

添加构建时依赖：

    depot add --build libffmpeg-dev

列出依赖：

    depot list
    depot list --build

生成元包：

    depot make       # 生成运行时依赖包
    depot make --build  # 生成构建时依赖包

依赖
----

* Perl 5.10+
* libdpkg-perl
* libfile-slurp-perl
