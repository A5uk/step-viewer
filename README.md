# STEP 3D 模型查看器 Pro (纯前端 / 离线 PWA / 单文件版)

## 核心功能
- **快捷零件交互（类似 CAD 手感）**：在 3D 视口单击任意零件表面即可弹出悬浮快捷条，一键 **🙈 隐藏**、**👻 单零件半透明**、**🔍 孤立** 或 **🎯 聚焦**；支持 **鼠标悬停 + `Tab`** 秒藏零件、**`Shift + Tab`** 逐个恢复。
- **CAD 智能测量 (`M`)**：基于 STEP B-Rep 拓扑面自动识别 **平面**、**圆柱/圆孔** 与 **顶点**，支持悬停整面高亮、单项直读（Ø 直径 / R 半径 / 面积）及两项组合计算（平行面间距、两面夹角、孔心距、孔心到面距离、点到面距离与红绿蓝 ΔX/ΔY/ΔZ）。
- **专业 CAD 渲染**：带边线上色 / 着色 / 工程描线 (HLR) / 线框，支持特征角度、透明度与描线颜色调节及多模式自动染色。
- **剖面视图 / 爆炸视图 / 3D 批注图钉 (`P`) / 视角魔方 (ViewCube) / 正交投影 / 2× 无 UI 高清截图**。
- **手机端自适应布局**：小屏设备自动收起右侧抽屉、优化顶部滑动工具栏与安全区适配，并针对触控手势优化点选容差。

---

## 隐私与安全
所有 `.step` / `.stp` / `.iges` 模型均在本地浏览器内存（WebAssembly）中解析渲染，**不会上传至任何服务器**，可放心用于查看内部图纸。

## 开源致谢 (Credits & Licenses)
本项目基于以下优秀开源项目构建：
- [Three.js](https://github.com/mrdoob/three.js) — MIT License
- [occt-import-js](https://github.com/kovacsv/occt-import-js) — MIT License
- [Open CASCADE Technology (OCCT)](https://dev.opencascade.org/) — LGPL-2.1 License
