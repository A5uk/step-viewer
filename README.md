# STEP 3D 模型查看器 (纯前端 / 离线 PWA / 单文件版)

纯浏览器端运行的高性能 STEP / IGES 3D 模型查看器，支持 SolidWorks 风格带边线上色、自动染色、零件树、爆炸视图、顶点吸附测距，并自动记忆背景色与描线偏好。

## 用法一：生成“真·单文件 HTML”（免服务、直接双击、可收藏）
1. 确保 `libs/` 目录包含 4 个核心依赖文件。
2. 双击运行 `打包成单文件HTML.bat`。
3. 生成的 `STEP查看器_独立版.html`（约 7 MB）可直接双击在浏览器打开，按 `Ctrl + D` 收藏即可永久离线使用，无需启动任何 `.bat` 服务。

## 用法二：GitHub Pages 离线 PWA 部署
1. 将本仓库（含 `libs/`）推送到 GitHub。
2. 进入仓库 **Settings → Pages → Build and deployment**，Branch 选择 `main` / `/ (root)` 并保存。
3. 联网打开一次生成的 `https://<你的用户名>.github.io/<仓库名>/` 网址，Service Worker 会自动缓存全部资源，之后断网也能直接点书签或安装为桌面应用打开。
