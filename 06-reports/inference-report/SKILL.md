---
name: inference-report
description: 推理测试报告。适用于HTML及Excel、汇报图、PDF。
---

# 推理测试报告

按需求选择交付格式。多个格式复用同一批次数据，核对百分位、单位及吞吐分母。客户专属样式按需选用。

## 操作与判定

每行保留运行 ID、模型、量化、硬件卡数、输入输出长度、缓存条件和并发。分别展示 TTFT、TPOT、输出吞吐与成功率。单卡吞吐以集群输出吞吐除以参与服务的卡数计算。先导出明细表，再按需要制作 HTML、PDF 或汇报图。缺失值明确标注，条件不同的样本分组展示。

## 生成明细和图表

先在独立目录运行示例。用实际数据替换全部 demo 行，保留表头。每个运行编号唯一。输出目录必须是新目录。

~~~bash
python -m pip install -r requirements.txt
python report.py example.csv demo-output
python report.py results.csv delivery
~~~

[输入模板](example.csv) 采用 UTF-8。total 为计划样本或请求总数，success 为成功数。精度填 correct，失败计入分母。性能填 output_tps（整个服务的输出 token/s），P90 以毫秒计。不要将平均时延写入 P90 列。缺失项留空。保存原始日志和数据集摘要，交付时核对运行编号。

输出 Excel 筛选表和 HTML 图表。打开 HTML 选择横向打印为 PDF。不同量化、硬件、输入长度及缓存条件分组判断。
