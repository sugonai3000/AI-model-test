# 协作指南

1. 从 main 建个人分支，使用自己的 Git 身份。一个模型或工具保留一个入口，配置差异写入 references/compatibility.md。
2. 新建模块时将 templates/SKILL.md.in 和 manifest.yaml 复制到分类目录下的同名子目录，前者改名为 SKILL.md。补齐名称、分类、维护人、脚本、配置和 CHANGELOG.md。公共脚本由 common 字段声明文件名。
3. 修复、功能、破坏性变更分别递增补丁、次版本、主版本。同步清单和变更记录。新版本默认 pending，现场复测后用 [验证模板](templates/validation.md) 存档，填写 verified_by、last_verified 和相对技能目录的 evidence，再标为 verified。
4. 按 [数据安全规范](standards/data-security.md) 检查差异。先 git add 本次文件，再执行 python tools/statistics.py --write 和 python tools/package.py。检查首页并暂存。打包只纳入 Git 已登记路径的工作区内容，发布前确保工作区干净。
5. 提交 PR，附验证范围及回退方式，建议另一位同事审核后合并。分工确定后补充 CODEOWNERS。提交计数使用 Git 作者，团队账号的历史贡献无法拆分。
