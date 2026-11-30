class_name CefBridge
extends RefCounted
## CEF bridge bootstrap for the shared bounded Minerva JavaScript API.

static var BRIDGE_JS: String = MinervaBridge.BRIDGE_JS

const THEME_STYLE_ID := "minerva-host-theme"


## Publish the inherited host palette without styling a page that ignores it.
static func plugin_theme_css(theme_owner: Control) -> String:
	if theme_owner == null:
		return ""
	var rules := PackedStringArray()
	var canvas := theme_owner.get_theme_stylebox("panel", "PanelContainer")
	if canvas is StyleBoxFlat:
		var flat: StyleBoxFlat = canvas
		_append_color(rules, "canvas", flat.bg_color)
		rules.append("--minerva-color-scheme:%s;" % ("dark" if flat.bg_color.get_luminance() < 0.5 else "light"))
	_append_color(rules, "text", theme_owner.get_theme_color("font_color", "Label"))
	var input := theme_owner.get_theme_stylebox("normal", "TextEdit")
	_append_style_color(rules, "input-fill", input)
	_append_color(rules, "input-text", theme_owner.get_theme_color("font_color", "LineEdit"))
	_append_style_color(rules, "border", input, true)
	_append_style_color(rules, "button-fill", theme_owner.get_theme_stylebox("normal", "Button"))
	_append_style_color(rules, "button-hover-fill", theme_owner.get_theme_stylebox("hover", "Button"))
	_append_color(rules, "button-text", theme_owner.get_theme_color("font_color", "Button"))
	_append_style_color(rules, "accent", theme_owner.get_theme_stylebox("focus", "TextEdit"), true)
	return ":root{%s}" % "".join(rules)


static func _append_style_color(rules: PackedStringArray, name: String, style: StyleBox, border: bool = false) -> void:
	if style is StyleBoxFlat:
		var flat: StyleBoxFlat = style
		_append_color(rules, name, flat.border_color if border else flat.bg_color)


static func _append_color(rules: PackedStringArray, name: String, color: Color) -> void:
	rules.append("--minerva-%s:#%s;" % [name, color.to_html()])
