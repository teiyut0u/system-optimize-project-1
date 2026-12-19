本repo在llvmorg-23.1.5 的 BOLT 中新增的一个优化 pass：为热循环中的间接聚集访问（gather load）插入软件数据预取指令。

# patch

patch 在 [`patch/prefetch-insertion.patch`](patch/prefetch-insertion.patch)

应用patch：

```bash
git apply patch/prefetch-insertion.patch
```

# docker

## 获取镜像

推荐直接从网盘获取镜像

### 获取打包好的镜像

可以在[https://pan.baidu.com/s/17QOBgWnd9H4URrciLc1v_g?pwd=nubh](https://pan.baidu.com/s/17QOBgWnd9H4URrciLc1v_g?pwd=nubh) 获取`bolt-prefetch.tar.xz`

解压导入命令为：
```bash
xz -dc bolt-prefetch.tar.xz | docker load
```

### 打包镜像

docker 打包相关文件在 [`docker/`](docker/)

其中，[`docker/build.sh`](docker/build.sh)为镜像构架脚本，该脚本假设 `workload/cpu2026/` 里有speccpu2026。

## 使用镜像

[`docker/launch.sh`](docker/launch.sh)为启动脚本，默认镜像为`bolt-prefetch:dev`

`docker/launch.sh --help`会输出详细的使用信息。推荐使用启动脚本，可以自动完成一些配置。

假设存在默认镜像，可以一键运行所有流程 `docker/launch.sh run_all.sh`，其中结果会放在`results/`

# 设计文档

设计文档在 [`design_document/design_document.pdf`](design_document/design_document.pdf)

