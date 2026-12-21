# 踩过的坑与处置

每条都是实测踩出来的（2026-10~11，GLM5.3 / ACB 0.6.0 / evalscope 1.8.0）。按数据集分组。

## 通用

### acb 不在 PATH，或 import 成功但 `acb` 命令找不到
`acb` 是 console script（`acb=aiclusterbench.cli.main:main`）。容器外常常只有源码没有入口：
```bash
export PYTHONPATH=<aiclusterbench 源码目录>
python3 -c "import aiclusterbench; print(aiclusterbench.__file__)"
pip install -e <aiclusterbench 源码目录>     # 装出 acb 命令
```
只设 PYTHONPATH 时没有 `acb` 命令，得用 `python3 -c "from aiclusterbench.cli.main import main; main()" exec ...`，或者干脆进镜像里跑。

### 同一份 venv 在登录节点不能用（而且现在已经半坏）
`python3 -m venv --system-site-packages` 建出来的 `bin/python3` 是软链到 `/usr/local/bin/python3`，登录节点没有这个路径就全废（`No such file or directory`）。venv 是在容器里建的、也只在容器里可用。跨节点复制 venv 不成立。

2026-11-13 复查 `/public/home/USER/1030/acc-env`：**`bin/python` 与 `bin/python3` 已经整个不见了**，
只剩 `activate`、`evalscope` 等脚本，任何带该 shebang 的入口都会 `bad interpreter`。`site-packages`
里只有 33 个 dist-info（其余依赖靠 `--system-site-packages` 来自系统 python）。所以这个目录现在只能
当**依赖清单**用：要复现就 `python3.12 -m venv`（别加 `--system-site-packages`）+ `pip install -r`，
不要 `cp -r` 过去。清单与各部件体积见 `references/env-inventory.md`。

### 镜像不用拷，用 Dockerfile + images.txt 重建
`p5c4:/data/docker` 有 398 个镜像共 730 GB，DeepSWE 部分约 420 GB（runner 38.6 GB + 113 个基础镜像）。
`docker save` 一个 runner 就 38 GB，跨集群搬不现实。正确做法是拿 `Dockerfile` 重建 runner、
拿 `images.txt` 重拉 113 个基础镜像（`pull_images.sh` 是增量的）。

### evalscope 版本必须锁 1.8.0
ACB 的 `inference_acc` 直接调 evalscope `run_task`，1.9+ 的注册名与参数有变（实测 `Benchmark gpqa not found` 一类报错）。装环境时锁版本：
```bash
pip install evalscope==1.8.0
```

### 集群没有外网 → 数据集必须离线预置
临场下载会卡在 DNS/超时。用 ACB 的 pack manager 在有网环境打好 pack，再 rsync 进集群。pack 放好后配 `dataset_path`，别指望默认 `/workspace/datasets`。

### rc=0 不等于成功
ACB 的 benchmark 层失败（端点 404、参数不合法、超时）照样返回 0。判据是结果 JSON 的 `status`，以及 `performance` 是否存在。`score.py` 就是靠这个判断"这份 JSON 有效吗"。

### `temperature: 1.0` 被写成 `1`
YAML 里 `1.0` 是浮点、`1` 是整数，透传给 evalscope 后行为可能不同（`do_sample` 判定）。写明确的小数。

### 换端点不重启、不重新下发
`api_url` 改了只对新下发的进程生效。跑了一半的轮次要作废重跑，ACB 不支持中途换端点。

## GSM8K

### 开了 thinking → 跑到 40 多条后 32 并发全部卡死
症状：日志停在中间，请求无响应，GPU 并不忙。
根因：数学题的推理链把 `max_tokens` 预算顶满，32 个并发一起卡在生成上。
处置：GSM8K **不要**加 `enable_thinking` / `reasoning_effort`，用 greedy（`temperature: 0.0`）+ 16384 即可。12 分钟跑完 1319 题。

### 97.57% 和 97.35% 哪个是真的
两轮同参数（10-31 与 11-01）差 0.22 pt，落在 99% CI（±1.1 pt）内，属正常波动。报数取最后一轮（final），并把 CI 一起给出来。

## MMLU-Pro

### greedy（T=0）会陷入循环
症状：单题 160 s 以上，然后整轮被 300 s 超时打断。
根因：模型在 `ANSWER:` 之后继续自我复核，停不下来。
处置：`temperature: 1.0` + `top_p: 0.95` + `do_sample: true` + `stream: true` + `request_timeout: 1800`。改完单题 7~11 s，且稳定以 `ANSWER: X` 收尾。

### 16K 上限 → 分数只有 79~80%
截断率 14.38%（engineering 30.03%、law 24.16%），截断的题拿不到答案直接判错。不是模型不行。给到 128000 后升到 87.81%。

### 分数取不到 / 取到 failed
ACB 层 `results/acc/ACC-02/*.json` 长期 `status=failed`、**没有 `performance` 字段**。MMLU 的分只在 evalscope 报告里：`<work_dir>/<ts>/reports/<model>/mmlu_pro.json` 的 `score`。看到 4 份 failed JSON 不要慌，那是 ACB 壳的记账，不是结果。

### `enable_thinking` 放错位置
它不是 evalscope 的顶层参数，必须放在 `generation_config.extra_body.chat_template_kwargs` 里才会进请求体。

### 冒烟分数虚高
`--limit 20` 出来的 92.86% 之类没有统计意义（样本 20 条，且抽样偏前面的简单题）。冒烟只看通不通。

## DeepSWE

### 某题 reward=0 但轨迹明显在干活
先看 `model.patch` 字节数。0 字节 = agent 会话没产出任何改动（`NonZeroAgentExitCodeError exit=137` 或会话异常），属运行期故障，补跑；不要算模型失败。

### 多道不相干题同时零分
残留容器/网络污染导致串题。清理 `__[a-z0-9]{7}-(main|pier-egress-proxy)-1` 命名的容器与网络后再跑。**只删这种命名的**，`docker system prune` 会连累同事的容器。

### `apply_failed=1` 或 `p2p_total>0 且 p2p_passed=0`
典型的串题特征：补丁打到了别人的仓库。同样按故障重跑。

### 补跑提高了并发
`task_concurrency` 必须与主轮一致（现为 c=4），否则结果不可比，也无法解释分数变化。若主轮是 c=2 的旧结果，补跑也应回到 c=2。

### c>2 时成组出现零分
并发越高，容器/网络名字冲突与仓库串用的窗口越大。每轮开跑前确认 `docker ps -a` 无残留的 `__[a-z0-9]{7}-(main|pier-egress-proxy)-1`；跑完先看是否出现同一时间段多题同时 `reward=0` 且 `model.patch` 为 0 字节，有则按串题重跑那几题。

### 判分看 ACB 面板的 passed
那个字段只看进程退出码，几乎全 PASS。真分在 `verifier/reward.json` 的 `reward`。

## 归档

### predictions 把包撑到 GB 级
MMLU 的逐条回答 `predictions/*.jsonl` 约 3 GB，对复算结论没有用。`archive_acc.sh` 默认剔除；确实需要就单独拷。

### 结果目录是 root 建的
容器里跑出来的结果属主是 root，`cp -r` 会失败。用 `tar cf - | tar xf -` 或者先用同一用户重跑。
