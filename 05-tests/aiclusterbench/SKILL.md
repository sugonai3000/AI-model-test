---
name: aiclusterbench
description: AIClusterBench 评测。适用于Agent精度、性能与SLO。
---

# AIClusterBench 评测

SWE-bench Verified 单独运行。定长压测，分开记录阶梯探测和独立 seed 复测结果。

## 操作与判定

性能测试按 1、2、4 等并发递增，首次违反目标时在最后通过点与失败点之间细化，再使用独立种子复测。检查输出 token 总数除以有效耗时是否与输出吞吐一致。Agent 评测单列任务编号、运行环境、补丁应用及测试结果，环境失败与未解决分开统计。
