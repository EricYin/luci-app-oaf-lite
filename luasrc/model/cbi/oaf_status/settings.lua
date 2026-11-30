-- 设置页外壳。
-- 只借 CBI 的 Map/SimpleSection 拿到和「用户列表」「终端详情」一模一样的
-- 页面外框（主题头部、面包屑、内边距），表单本身全部交给模板里的手写 JS 发
-- Ajax —— 这条路由上没有任何 CBI 字段，所以 hideapplybtn 之类的开关留着，
-- 免得主题在页面底部画一排用不上的「保存 / 应用」按钮。
local m = Map("appfilter", translate(""), translate(""))

m:section(SimpleSection).template = "oaf_status/settings"

return m
