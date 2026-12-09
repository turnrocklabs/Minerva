class_name ConfigSettingsPersist
extends RefCounted
## Default persistence backend for PluginSettingsStore: reads and writes
## config_file.cfg via SingletonObject. Isolated in its own class so the store
## itself stays free of autoload references and remains unit-testable.


func read(section: String, key: String) -> Variant:
	if section == PluginSettingsStore.PROVIDER_SECTION:
		var provider := SingletonObject.provider_from_key(key)
		if provider < 0:
			return null
		return SingletonObject.is_provider_enabled(provider as SingletonObject.API_PROVIDER)
	return SingletonObject.get_config_file_value(section, key)


func write(section: String, key: String, value: Variant) -> void:
	if section == PluginSettingsStore.PROVIDER_SECTION:
		var provider := SingletonObject.provider_from_key(key)
		if provider >= 0 and value is bool:
			var enabled: bool = value
			SingletonObject.set_provider_enabled(provider as SingletonObject.API_PROVIDER, enabled)
		return
	SingletonObject.save_to_config_file(section, key, value)
