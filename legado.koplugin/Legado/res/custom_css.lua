return [[
/* 段评样式速查（如 [12] 或 [评]）
 * .legado-review-marker-bracket：用 display: none 隐藏方括号。
 * .legado-review-marker-value：用 text-decoration: underline 给数字或“评”加下划线。
 * .legado-review-marker-count::before：用 content: "评" 把数字 12 显示成“评12”。
 * sup.legado-review-marker > a：用 color 改链接文字颜色，或用 background-color 加底色。
 * 将 [评] 改成 [♡]：用下方心形示例，保留括号，数字不变。
 */
/*
sup.legado-review-marker .legado-review-marker-bracket {
    display: none;
}
sup.legado-review-marker .legado-review-marker-count::before {
    content: "评";
}
*/

/* 心形示例 */
/*
.legado-review-marker-value:not(.legado-review-marker-count) {
    display: none;
}
.legado-review-marker-value:not(.legado-review-marker-count) + .legado-review-marker-bracket::before {
    content: "♡";
}
*/
]]
