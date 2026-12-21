# DeepSWE × ACB 踩坑手册

按「症状 → 根因 → 处置」组织。每条都来自实际故障，不是推测。

---

## 一、串题（cross-task contamination）——最贵的坑

### 症状
- 某题分数异常低，但 agent 轨迹看起来在正常干活
- `reward.json` 里出现 `apply_failed: 1`，或 `p2p_total > 0 且 p2p_passed == 0`
- 同一轮里多道不相干的题同时掉零分
- 容器名里两个不同题目共用一个后缀，或容器数与并发数对不上

### 根因（三条互证，缺一不可）
1. **宿主机残留**：上一轮被中断后留下 pier 网络（实测一次积了 26 个）、镜像（100+）、被 kill 的容器。pier 用 `_sanitize_docker_compose_project_name(session_id)` 生成 compose 项目名，`{task}__{7位随机}`，残留网络会让新容器加入旧网络。
2. **题目名截断**：pier 把容器名压到 32 字符，长题目名被截断成共享前缀，不同题撞名。
3. **构建上下文复用**：`docker-compose-build.yaml` 里 `services.main.build.context: ${CONTEXT_DIR}`，在残留环境下会复用别的题的构建上下文，容器里的 `/app` 装的是错的仓库。

### 处置
- **下发前必须过 `scripts/preflight.sh`**：残留容器 = 0、残留网络 = 0，否则 exit 1。这是唯一有效的预防手段。
- **全程挂 `scripts/sentinel.sh`**：`kill=1`，抓到串题当场 kill 掉那个容器。
- **绝对不要 `docker system prune`**。集群是多人共用，实测存在同事的 `pg17` / `jk_bench_*` / `op_test_*` 容器，prune 会一起删掉。只清 `__[a-z0-9]{7}` 这种 pier 命名模式的。

### 哨兵的三个版本演进（不要退回旧逻辑）
| 版本 | 修的问题 |
|---|---|
| v2 | 判定改成 `git merge-base --is-ancestor <base_commit> HEAD`。**不能用 HEAD == base_commit**，agent 自己会 commit，HEAD 必然变，用相等会全天误杀。 |
| v3 | 容器名改**前缀匹配**。pier 截断到 32 字符，精确匹配会漏掉长名题（实测漏了长题目名那批）。前缀有歧义时记 `AMBIG` 不判定。 |
| v4 | `docker exec` 返回空不再当串题。容器正在退出/exec 超时时 probe 返回空，v3 会直接 kill（实测误杀了 `fd-deterministic`）。现在：空 → 重试一次 → 仍空记 `GONE`；命中 BAD → 5 秒后复判，**两次一致才 kill**，否则记 `FLAKY`。 |

---

## 二、空补丁（EMPTY_PATCH）——最容易误判成「模型不行」

### 症状
`reward=0`，`patch_bytes=0`，没有任何异常记录，看起来就是模型没做出来。

### 实例
`kea-atomic-signal-selectors`：首轮 0/12 F2P、139/139 P2P 全过、`model.patch` 为 **0 字节**（113 题里唯一一道）。判断为「模型没实现功能」。补跑后 **12/12 满分**。

### 结论
`reward=0` 且 `patch_bytes=0` 一律视为**基础设施 / agent 会话故障**，必须重跑，不能计入模型能力。

`verify_run.py` 已内置这条规则（`EMPTY_PATCH` 标记，只在未满分时触发）。

### 排查顺序
1. 看 `jobs/<ts>/exception.txt` 是否有 `NonZeroAgentExitCodeError ... exit 137`（OOM/被 kill）
2. 看 `trial.log` 末尾有没有被外部中断
3. 都没有 → 直接重跑，别猜

---

## 三、判分口径——只认 reward.json

| 来源 | 可信度 |
|---|---|
| `jobs/<ts>/verifier/reward.json` | **唯一权威** |
| ACB 面板 `passed` 字段 | 只看进程退出码，会把环境错误当通过，**不可用** |
| `tests/test.sh` 里的 trap 写法 | 失败分支会写 `-1` 而不是 `1`，直接用会算错 |

`reward.json` 关键字段：
```json
{"reward": 0/1, "f2p_total": N, "f2p_passed": N,
 "p2p_total": N, "p2p_passed": N, "f2p": 0~1, "p2p": 0~1,
 "partial": 0~1, "apply_failed": 0/1}
```

### partial 的定义（自制诊断指标，非数据集官方）
```
partial = (f2p_passed + p2p_passed) / (f2p_total + p2p_total)
```
按题求值后再做**宏平均**，所以和「全部用例的微平均」不是一回事。用途是区分「差 1 个用例」和「完全没做」。

报告里同时给三个数，避免口径混淆：满分率、平均 partial、用例级 F2P/P2P 微平均。

---

## 四、网络 / 代理

- egress 只走 squid `1.2.3.4:3128`，容器内 `no_proxy` 必须包含 `1.2.3.4/16,1.2.3.4,localhost,local-vllm`，否则访问推理服务会被代理拦。
- `-v $ROOT/dockercfg:/root/.docker` 不能省。容器内 docker CLI 读不到宿主机的 proxy 配置，就不会给 `docker build` 注入 `HTTP_PROXY`，pier 建 egress-proxy 时 `apt install squid` 必报 `Unable to locate package squid`。
- `DOCKER_BUILDKIT=0` **只写在 `docker run -e` 里**。曾 export 到宿主机全局环境，反而让旧 builder 拿不到代理，出现同样的 squid 报错。

### 环境敏感题（已知）
`httpx` 系列三题对 egress 敏感：
| 题目 | 两轮 P2P 失败数 |
|---|---|
| httpx-deterministic-cookie-store | 1227/1281（两次完全一致） |
| httpx-multipart-response-parsing | 1218/1272（两次完全一致） |
| httpx-streaming-json-iteration | 1350/1404（两次完全一致） |

F2P 几乎全过（115/115、122/122、106/108），失败集中在 P2P。两轮数值逐位一致说明**不是模型随机性**，是测试用例与沙箱网络耦合。同时这也反过来证明判分链路可复现。

---

## 五、外部中断——没有退出码就什么都判断不了

### 实例
全量跑到第 36 小时（09:32:17）被外部中断：`deepswe-<tag>` 容器与 tmux `onepass` **同时消失**，日志末行停在 `starting task=vitest-duration-sharding`，**无 Traceback**。

排除 OOM 的证据：内存 755G 余 665G、load 2.1、docker 守护未重启。

### 教训
`docker run --rm` + 前台运行 + session 被外部杀掉 → 容器一并消失，**拿不到退出码**。

### 处置
`run_rest.sh` / 正式入口都带 EXIT trap：
```
[ts] EXIT rc=N —— 若此处无紧随其后的 ACB rc，说明脚本被外部中断
```
判断一轮是否正常结束，就看 `runner-<tag>.log` 里 `EXIT rc=` 前面有没有 `ACB rc=`。

---

## 六、并发与耗时（c=2 实测）

| 维度 | 数值 |
|---|---|
| 单题耗时 | 约 40 分钟（波动 25–70 分钟） |
| 113 题总耗时 | 约 36 小时 |
| 10 题补跑（c=2，5 波） | 约 4 小时 |
| 慢题 | `yjs-map-conflict-detection` 单题 51 分钟 |

`task_timeout_seconds: 10800`（3 小时）足够，不要为了「快」调小——超时会被记成 `AGENT_ERROR`，白跑。

---

## 七、目录权限

ACB runner 容器以 root 创建 `runs/<tag>`，普通用户随后**无法写入**。
- 症状：`archive_run.py` 报 Permission denied，或补跑结果写不进去
- 处置：把结果复制成自己的目录再交付（`cp -r` 到 `runs/DELIVER_*`），不要 chown 共享目录
