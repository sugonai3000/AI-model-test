---
name: kimi26-deploy
description: 用于 Kimi K2.6 W4A16 的单机 8 卡 DCU Docker部署、启动参数核对和服务验收。仅适用于该权重规格。
---

## 随包脚本

先替换双下划线账号占位符，核对现场地址、权限和设备占用。未经授权不启停服务。

在宿主机修改 scripts/create_container.sh 的挂载、用户和设备，确认特权容器获准。将 scripts 放到工作目录挂载源，bash create_container.sh 进入容器后 bash start.sh。原脚本监听所有接口，先核对访问范围。

## 历史说明


# Kimi K2.6 W4A16

## 部署前

先用 inference-preflight 核对镜像、权重分片、可用设备、显存与端口。核对容器内 8 张卡、设备映射、共享内存和 NUMA 拓扑。历史镜像使用 SGLang 0.5.10rc0，确认支持 dcu_mla。历史 NUMA 顺序为 0 0 0 0 1 1 1 1，换机器须重新核对。

## 启动模板

历史配置尚未在当前环境复测。先在目标容器设定 MODEL_PATH、MODEL_NAME 和 PORT，检查启动器帮助与参数兼容性。仅在授权部署时执行。模板绑定本机，跨容器访问另核监听范围。若要求加载模型自定义代码，先审查来源和版本。

```bash
python3 -m sglang.launch_server --model-path "${MODEL_PATH:?}" --served-model-name "${MODEL_NAME:?}" --host 127.0.0.1 --port "${PORT:?}" \
  --dtype bfloat16 --pp-size 1 --page-size 64 --mem-fraction-static 0.9 --kv-cache-dtype fp8_e4m3 --chunked-prefill-size 16384 \
  --nnodes 1 --node-rank 0 --tp-size 8 --attention-backend dcu_mla --enable-torch-compile --max-running-requests 256 --context-length 262144 --disable-radix-cache
```

## 验收与回退

在同容器另开终端，设置相同 PORT，执行 `curl -fsS "http://127.0.0.1:$PORT/v1/models"` 核对模型名，再发短请求确认生成正常结束。首次编译与稳态分开计时。先验短请求，再逐级扩展上下文和并发。256 是请求上限，不能据此承诺 256 路同时跑满 256K。显存不足先降低并发，随后单独调整上下文。

记录镜像摘要、卡数、实际参数、日志位置和验收结果。失败时保留首个错误，仅停止本次启动的进程并恢复之前的参数。
