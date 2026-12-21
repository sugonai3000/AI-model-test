# 操作手册（runbook）

按顺序照做即可；每一步都有"怎么判断这一步过了"。

## 0. 铺工作区

```bash
mkdir -p ~/acc-run && cd ~/acc-run
cp -r <skill 目录>/scripts .
cp <skill 目录>/assets/acc_cases.yaml .
```

`<skill 目录>` 是本技能所在目录（与 `scripts/`、`references/` 同级）。之后所有命令都在 `~/acc-run` 下执行。

## 0.5 执行节点：不用手选

`run_acc.sh` / `precheck.sh` 会自己判断：本机 `docker info` 通就在本机跑；不通就依次探
`DOCKER_HOSTS`（默认 `p5c4`），谁能用就把命令 `ssh` 过去跑。共享存储下路径一致，产物照常落在
当前目录。要钉死节点用 `--host p5c4` / `--host local`。

判断这一步过没过：`precheck.sh` 第 0 项打印的节点，和你想的一致；如果打印
「本机与 p5c4 都不可用」，先修 `ssh -o BatchMode=yes p5c4 docker info`。

## 1. 确认要测什么（问人，不要猜）

1. 服务入口：`api_url` + served model id（`curl <入口>/v1/models` 的 `id`）。PD 分离时给 router，不是某个引擎 pod。
2. 测哪些数据集：三个都测 / 只测某一个。
3. `acc-packs` 在哪（离线 pack 根目录）。
4. DeepSWE 要不要跑（36 h，需要 docker 与 113 个题目目录）。
5. 是否有历史基线要对齐（换模型做回归时，参数必须与基线一致，否则不可比）。

## 2. 改 `acc_cases.yaml`

只改 `target` 段和 `run.dataset_path`：

```yaml
target:
  api_url: "http://1.2.3.4:9922/v1"
  model: "glm5.3-fp8"
  api_key: "EMPTY"
run:
  output_root: "./outputs/acc"
  dataset_path: "/public/home/USER/1030/acc-packs"
```

**不要顺手改 params**。改参数等于换了口径，历史分数就不能比了。确实要改，先读 `pitfalls.md` 对应数据集那一节。

## 3. 自检

```bash
bash scripts/precheck.sh
```

五项看结果：acb 版本、import、端点 200 且模型 id 匹配、pack 存在且样本数一致、DeepSWE 场地（docker 权限 / runner 镜像 / 113 个基础镜像 / 113 题 / dockercfg / 代理 / 残留容器）。全 OK 才继续。

**DeepSWE 首次在某台机器上跑，或换了节点，先过一遍 `deepswe-deploy.md`**：入口镜像、每题基础镜像、出口代理、docker 地址池——这四项缺任何一项，第 4 项自检会直接 FAIL，或跑到中途成片零分。

只有 `PRECHECK: OK` 才往下走。

## 4. 冒烟（可选，但推荐）

大跑之前先用 `--limit` 验通路，10~20 条几十秒就出结论：

```bash
bash scripts/run_acc.sh --case ACC-01 --limit 10 --tag smoke
bash scripts/run_acc.sh --case ACC-02 --limit 20 --tag smoke
```

冒烟只看"有没有出结果、有没有报错"，**不看分数**（样本太少没有统计意义）。

## 5. 正式下发

单数据集：

```bash
tmux new -s acc1 -d "cd ~/acc-run && bash scripts/run_acc.sh --case ACC-01 --tag final"
```

MMLU-Pro（17 h）与 DeepSWE（36 h）务必挂 tmux：

```bash
tmux new -s acc2 -d "cd ~/acc-run && bash scripts/run_acc.sh --case ACC-02 --tag 20261112"
tmux new -s acc3 -d "cd ~/run/deepswe && bash scripts/run_acc.sh --case ACC-03 --tag 20261112"
```

看进度：

```bash
tail -f logs/ACC-02_20261112.log
cat logs/run_index_20261112.tsv
```

`run_index` 一行一个用例，跑完才有 `end` / `elapsed_s` / `rc`。**只有 start 没有 end = 还在跑或被中断。**

## 6. 取分

```bash
python3 scripts/score.py --all --root outputs/acc
```

输出示例（GSM8K）：

```
  分数 : 97.35%  (0.9735)
  样本 : 1319
  CI99 : 96.21% ~ 98.49%
  状态 : success   耗时 742 s
  来源 : outputs/acc/ACC-01/results_20261101_170930.json
```

DeepSWE 会额外列出「需重跑」的题。**需重跑的题必须先补跑，再报总分**；把故障题算成模型失败，分数会系统性偏低。

## 7. 只重跑失败/中断的题

按数据集分两种做法：

- **evalscope 类（GSM8K / MMLU）**：ACB 没有断点续跑，整轮重来最省事（GSM8K 12 min）。MMLU 若只是个别题超时，把 `request_timeout` 放大后整轮重跑，不要试图只补几条。
- **DeepSWE**：把待补题目目录单独放一份（`src/tasks_rest<N>/`），改 `acc_cases.yaml` 的 `deep_swe_path` 指向它，`--case ACC-03 --tag rest10` 再跑一轮。**`task_concurrency` 必须与主轮一致**，否则不可比。补跑的深水区做法（哨兵、分诊、合并）见技能 `deepswe-acb-onepass`。

## 8. 归档

```bash
bash scripts/archive_acc.sh --dest dist/acc_20261112 --tag 20261112 --total 113 --tgz
```

产出：`scripts/`、`cases/`（yaml + manifest）、`ACC-xx/{config,logs,results}`、`SCORE.txt`、`score.json`、`README.md`，以及 `dist/acc_20261112.tar.gz`。

归档里剔除了 `predictions/*.jsonl`（MMLU 逐条回答，3 GB 级别）。需要逐条回答时回原机的 `outputs/acc/ACC-02/.../predictions/` 拿。

## 换模型做回归

1. 复制 `acc_cases.yaml` 为 `acc_cases_<model>.yaml`，只改 `target.model` 与 `output_root`（分开存，别覆盖上一轮）。
2. 参数一个字都不改，直接 `CASES=acc_cases_<model>.yaml bash scripts/run_acc.sh --all --tag <model>`。
3. 与 `references/baseline-20261110.md` 的数对照；三个数据集都掉才是模型差异，只掉一个先怀疑跑到一半出故障。

## 换端点/中途服务重启

`acc_cases.yaml` 的 `api_url` 改了之后**必须重新下发**，不能指望在跑的进程自动切。已经跑了一半的轮次作废（ACB 不支持中途换端点），重跑。

## 判结束

| 现象 | 含义 | 处理 |
| --- | --- | --- |
| `run_index` 有 end 行、rc=0 | 正常结束 | 取分 |
| 有 end 行、rc≠0 | 进程非 0 退出 | 看日志尾部 |
| 只有 start 行 | 还在跑，或 shell 被关 | `ps` 看进程；tmux 里跑就不会丢 |
| 结果 JSON 有 `status=failed` | benchmark 层失败 | 看日志尾部报错，多半是端点/参数/超时 |
