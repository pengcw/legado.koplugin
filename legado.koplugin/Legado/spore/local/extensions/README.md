# 扩展评价书源

本目录存放基于标准 Legado BookSource JSON 的内置评论适配规则。
目前已有适配器：大灰狼、光遇、晴天、书山聚合。

legado 书评实际上是一个网址,我们可以用书源规则去清洗规范化。

- 使用 `ruleContent.content` 获取评论并生成 HTML。
- `review_ext.lua` 根据原书源标识选择对应 JSON。
- `bookSourceUrl` 中的 `.invalid` 仅为占位符，运行时替换为实际页面来源。
- 新增适配：添加 JSON，并在 `review_ext.lua` 中注册对应关系。

扩展请求不继承原书源的登录状态。

## 不写适配器，或用正文规则提取

没有匹配的适配器时，插件通过本地解析扩展渲染评论网页，再在 KOReader 内显示静态预览，不依赖设备的外部浏览器。
内置适配器可通过结果根节点 `<section class="legado-comments" data-legado-review-status="unsupported">` 明确拒绝某个链接，触发一次同样的网页预览。抓取失败、部分成功、确认无评论均不触发回退。

[HTML 书评规则示例（离线）](review_html_example.json) 用 `@css:.review-list,.review-empty@html` 只提取评论区或站点明确给出的空状态，不需要 JS。示例不注册到内置路由，也不访问网络；实际编写时，将选择器换成目标站点的结构。规则找不到内容时，书评弹窗不会展示正文引擎回退的原始整页。
