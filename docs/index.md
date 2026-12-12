# 文档入口

声邻在已配对的 Mac、iPad、Android 和 Windows 设备间协调录音时的媒体音量。Mac 支持按应用和网页保护输出，也可以接收其他三端共享的麦克风。

| 要了解 | 以此为准 |
| --- | --- |
| 当前可用功能、使用方式、实现入口与限制 | [README](../README.md) |
| 已确认的多设备目标、用户可见规则与范围 | [产品要求](prd/index.md) |
| 多端必须共同遵守的职责与状态边界 | [跨端技术契约](product-tdd/index.md) |
| 功能需求、设计参数、耦合反例与调节顺序 | [公理设计矩阵](product-tdd/axiomatic-design.md) |
| 已完成的产品及离线验证、尚未验证的边界 | [验证记录](validation.md) |
| 建立产品前的真机可行性实验 | [可行性记录](feasibility.md) |
| 当前多设备工作、建议与待定问题 | [多设备任务包](../tasks/multi-device-volume/packet.md) |
| 按应用音频协同的决策、授权与剩余验收 | [按应用任务包](../tasks/application-audio-coordination/packet.md) |

产品要求和跨端技术契约记录已接受的后续目标；实现现状以 README 和代码为准，实验观察以对应验证记录为准。Task Packet 只保存这项工作尚需处理的临时状态，形成稳定决策后应更新相应文档，并在任务完成时移除。
