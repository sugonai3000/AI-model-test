# DeepSWE 环境部署（容器类数据集）

DeepSWE 和前两个数据集不是一回事：GSM8K / MMLU-Pro 是「acb 进程直连服务」，DeepSWE 是
**在宿主机上拉起一堆兄弟容器**——每题一个仓库容器、一个 agent 会话、一个 verifier 容器，
还要建独立 Docker 网络。所以它多出一层「部署」，且这一层的失败不会表现为分数低，而是
**整轮起不来**或**成片零分**。

本文只讲部署。跑与取分见 `runbook.md` 与 `score.py`；串题哨兵、逐题分诊见技能 `deepswe-acb-onepass`。

## 0. 先决条件：运行节点必须有 docker 权限

```bash
docker info >/dev/null 2>&1 && echo OK || echo "无权限"
```

**登录节点 bastion 上跑不通**：`USER` 的组是 `daihw01,video`，不在 `docker` 组（该组为空），
`/var/run/docker.sock` 是 `root:docker 660`，`docker info` 直接
`permission denied while trying to connect to the Docker daemon socket`。

历史几轮实际是在**有 docker 权限的节点（p5c4）** 上跑的（见 `build_runner.sh` 注释
"Build the DeepSWE runner image on p5c4"）。

**这条路已经自动化了**：`scripts/exec_host.sh` 在 `run_acc.sh` / `precheck.sh` 里先探本机
`docker info`，不通就 `ssh` 到 `DOCKER_HOSTS`（默认 `p5c4`）执行整条命令；`/public/home` 是共享
存储，工作目录与题目路径不变，所以只是在哪台机器上起容器不同。显式指定用 `--host p5c4` 或
`--host local`。下面三条手工路只在自动探测失败（ssh 免密没配）时才需要：

1. 换到有权限的节点执行整套 `run_acc.sh`（等价于 `--host <节点>`）；
2. 让管理员把账号加进 `docker` 组（重新登录生效）；
3. 用 `sg docker -c "bash scripts/run_acc.sh ..."`，前提是组已加入。

`run_acc.sh` 的 DeepSWE 分支会挂 `-v /var/run/docker.sock:/var/run/docker.sock:ro`，
容器内的 ACB 靠它创建兄弟容器。**宿主机没权限，容器里也一样失败。**

## 1. 场地目录

```
<DEEPSWE_ROOT>/                      # 默认 /public/home/USER/1030/deepswe
├── src/tasks/                       # 113 题，每题目录：task.toml instruction.md environment/ tests/ solution/
├── src/tasks_rest10/                # 补跑用的 10 题子集（只含待补题）
├── Dockerfile                       # runner 镜像
├── images.txt                       # 113 行：每题的基础镜像
├── build_runner.sh                  # 构建 runner
├── pull_images.sh                   # 预拉 113 个基础镜像
├── setup_build_proxy.sh             # 配 ~/.docker/config.json 的 proxies
├── dockercfg/config.json            # 挂进容器当 /root/.docker
└── runs/<tag>/                      # 每轮产物
```

## 2. runner 镜像（`deepswe-runner:0.1`）

```bash
# 在 p5c4 上，tmux 里跑（首次约十几分钟）
cd /public/home/USER/1030/deepswe
bash build_runner.sh
docker images | grep deepswe-runner     # 期望 deepswe-runner 0.1
```

镜像内容（`Dockerfile`，16 步）：

| 层 | 内容 | 为什么要 |
| --- | --- | --- |
| base | `1.2.3.4:5000/jenkins/model_test_env/vllm:0.28.1rc1-ubuntu22.04-dtk2610-py3.12-scalex40-...` | **必须用本地已存在的镜像**，集群拉不到公网 base |
| L1 | pyyaml / requests / omegaconf / docker / rich … | ACB 自身运行依赖 |
| L2 | `datacurve-pier==0.3.1` | 沙箱编排器；v1.1 题库要求 pier > 0.3.0 |
| L3 | numpy / pandas / scipy（缺才装） | pier 已带大部分，只补差值 |

构建时 `http_proxy=http://1.2.3.4:3128` 由 `ARG ACB_PROXY` 注入，`no_proxy` 必须含
`1.2.3.4/16`——否则容器访问 `1.2.3.4:9922` 会被代理接走，直接连不上服务。

## 3. 预拉 113 个基础镜像（离线前提）

每题的环境镜像来自 `public.ecr.aws/d3j8x8q7/swe-bench-202605:<hash>-v1.1`，共 **113 个**。
集群无外网，**必须在有代理时先拉完**，否则跑到某题才 `docker build` 失败：

```bash
cd /public/home/USER/1030/deepswe
bash pull_images.sh                  # 有则 skip，无则 pull，逐行写 pull.log
tail -3 pull.log                     # 期望 ALLDONE ... fail=0
grep -c '^\[.*\] skip' pull.log      # 重跑时全 skip 即已铺满
```

`pull_images.sh` 只读 `images.txt`、已存在就跳过，可反复执行。

另外 `setup_build_proxy.sh` 会把 `public.ecr.aws/docker/library/ubuntu:24.04` 重新 tag 成
`ubuntu:24.04`——pier 的 verifier 环境按短名引用它，缺这个 tag 会在判分阶段才报错。

## 4. dockercfg

`run_acc.sh` 把 `<场地>/dockercfg` 挂到容器的 `/root/.docker`。这份配置实际只含
**`proxies`**（`config.json` 的键只有 `proxies`，`auths` 为空），作用是让容器内的
docker build / pull 走出口代理；镜像本身是匿名可拉的 `public.ecr.aws`。

换节点或换账号时重建：

```bash
bash setup_build_proxy.sh            # 会先备份已有 config 到 config.json.bak.dsw
```

## 5. 服务侧：容器怎么找到 9922

`run_acc.sh` 已处理，改端点只需改 `acc_cases.yaml` 的 `docker.model_host/port`：

```
--add-host local-vllm:1.2.3.4
-e PIER_LOCAL_VLLM_HOST=1.2.3.4  PIER_LOCAL_VLLM_PORT=9922
-e no_proxy/NO_PROXY=1.2.3.4/16,1.2.3.4,localhost,local-vllm
```

配置里的 `api_url` 写的是 `http://local-vllm:9922/v1`（容器内别名），不是真实 IP——
所以 `acc_cases.yaml` 里 `target.api_url` 与 `docker.model_host` 要指向同一台服务。

## 6. 容量

每题一套容器 + 一个 Docker 网络，`c=4` 即同时 4 套。每题的资源写在 `task.toml` 的
`[environment]` 里，典型值：

```toml
[environment]
cpus = 2            memory_mb = 8192        storage_mb = 20480
docker_image = "public.ecr.aws/d3j8x8q7/swe-bench-202605:<hash>-v1.1"
[agent]
timeout_sec = 10800.0    network_mode = "no-network"
```

即**每题 2 CPU / 8 GB / 20 GB**，`c=4` 时同时在跑的是 8 CPU、32 GB、80 GB 量级的瞬时占用。
`docker_image` 就是那个要预拉的基础镜像——113 题的清单 `images.txt` 正是从这里抽出来的。

| 资源 | 关注点 | 怎么查 |
| --- | --- | --- |
| Docker 地址池 | 池子不够时 pier 创建题目网络失败，表现为「整轮启动即失败」 | `/etc/docker/daemon.json` 的 `default-address-pool`，或起 5 个测试网络试 |
| 磁盘 | 113 个基础镜像 + 每题构建产物 + runs/ | `docker system df`；`df -h $(docker info --format '{{.DockerRootDir}}')` |
| CPU | 4 路 × 2 核 = 8 核，另加每题 build | `nproc`、`uptime` |
| 内存 | 4 路 × 8 GB = 32 GB 起 | `free -g` |

> 地址池不足**不是模型问题**，别把失败题算进分母。ACB 文档给的先例是 A6000 上 20 题
> `task_concurrency: 8`，说明 8 路在设计范围内。

## 7. 部署完的自检

```bash
bash scripts/precheck.sh          # 第 4 项专门查 DeepSWE 场地
```

它会核对：docker 权限与版本、runner 镜像、离线 agent 资产镜像、
`images.txt` 里 113 个基础镜像的缺失数、题目数、出口代理可达性、
残留 pier 容器/网络、dockercfg、docker rootdir 可用空间。

再补一条人工确认：**残留 pier 容器必须为 0**。有残留就先清

```bash
docker ps -a --format '{{.Names}}' | grep -E '__[a-z0-9]{7}-(main|pier-egress-proxy)-1$' | xargs -r docker rm -f
```

只删这个命名模式的，`docker system prune` 会连累同节点其他人的容器。

## 8. 常见部署故障

| 现象 | 原因 | 处置 |
| --- | --- | --- |
| `permission denied ... docker.sock` | 当前节点账号不在 docker 组 | 换节点 / 加组 / `sg docker -c` |
| `docker: command not found` 或 compose 缺失 | 节点没装 | 换节点 |
| 镜像 build 卡在 pip | 代理没配上或 `no_proxy` 漏了 172.20/16 | 重跑 `setup_build_proxy.sh` |
| 跑到某题 `pull access denied` / timeout | 该题基础镜像没预拉 | 补跑 `pull_images.sh` |
| 起 4 路后集体网络创建失败 | Docker 地址池不足 | 扩大 `default-address-pool` 或降并发 |
| 判分阶段找不到 `ubuntu:24.04` | 短名 tag 没建 | 重跑 `setup_build_proxy.sh` 的 tag 段 |
| 整轮结束但结果目录为空 | 容器内 ACB 找不到配置（相对路径） | 配置必须用绝对路径挂进容器，`run_acc.sh` 已处理 |
