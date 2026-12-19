# STEP 3D 模型查看器 Pro (v3 CAD 智能测量版)

## 核心功能
- **CAD 智能测量 (`M`)**：基于 STEP B-Rep 拓扑面自动识别 **平面**、**圆柱/圆孔** 与 **顶点**，支持悬停整面高亮、单项直读（Ø 直径 / R 半径 / 平面面积）及两项组合计算（平行面垂直间距、两面折弯夹角、两孔中心距、孔心到面距离、点到面垂直距离、红绿蓝 ΔX/ΔY/ΔZ）。点击空白处即可清空重测。
- **CAD 风格渲染**：带边线上色 / 着色 / 工程描线 (HLR) / 线框，支持特征角度、透明度与描线颜色调节。
- **自动染色与零件树**：CAD 柔和配色 / 随机换色 / 原始颜色 / 统一金属；支持 3D 单击选中、**孤立**、**透视其余**。
- **剖面视图 / 爆炸视图 / 3D 批注图钉 (`P`) / 视角魔方 (ViewCube) / 正交投影 / 2× 无 UI 高清截图**。

---
## 隐私与安全
所有 `.step` / `.stp` / `.iges` 模型均在本地浏览器内存（WebAssembly）中解析渲染，**不会上传至任何服务器**，可放心用于查看内部图纸。

## 开源致谢 (Credits & Licenses)
本项目基于以下优秀开源项目构建：
- [Three.js](https://github.com/mrdoob/three.js) — MIT License
- [occt-import-js](https://github.com/kovacsv/occt-import-js) — MIT License
- [Open CASCADE Technology (OCCT)](https://dev.opencascade.org/) — LGPL-2.1 License
---
