class_name MinervaBridge
extends RefCounted
## Holds the JavaScript bridge code that gets injected into webview panels.

const BRIDGE_JS: String = """
<script>
(function() {
	// Every script and same-origin descendant in this host-created document is
	// one trusted principal. Navigation is locked natively for its lifetime.
	const CONTROL_BYTES = 65536;
	const CAPABILITY = '__MINERVA_DOCUMENT_CAPABILITY__';
	const sendNative = window.sendIpcMessage.bind(window);
	const sendNativeData = window.sendIpcData?.bind(window);
	const pending = new Map();
	const documentListeners = new Set();
	const panelToolHandlers = new Map();
	let panelToolCatalogQueued = false;
	let panelToolCatalogRevision = 0;
	const MAX_PENDING = 128;
	const TIMEOUT_MS = 15000;
	const DICTATION_FINISH_TIMEOUT_MS = 155000;
	function request(type, payload, bulk = false) {
		if (pending.size >= MAX_PENDING) return Promise.reject(new Error('too_many_pending_calls'));
		const id = crypto.randomUUID ? crypto.randomUUID() : '' + Date.now() + Math.random();
		const bulkLimit = bulk && sendNativeData ? window.__MINERVA_PANEL?.bulk_payload_bytes : undefined;
		let encoded;
		try {
			const limit = bulkLimit ?? CONTROL_BYTES;
			encoded = JSON.stringify({capability: CAPABILITY, id, type, payload: payload || {}, ...(bulkLimit ? {bulk: true} : {})});
			if (new TextEncoder().encode(encoded).length > limit) {
				throw new Error('payload_too_large: this request exceeds ' + limit + ' UTF-8 bytes');
			}
		} catch (error) {
			return Promise.reject(error);
		}
		return new Promise(function(resolve, reject) {
			// A native dialog is user-paced, including minutes spent creating folders.
			const timeout = type === 'minerva.dictation' && payload?.action === 'finish'
				? DICTATION_FINISH_TIMEOUT_MS : TIMEOUT_MS;
			const timer = type === 'minerva.pickFolder' ? null : setTimeout(function() {
				pending.delete(id); reject(new Error('bridge_timeout'));
			}, timeout);
			pending.set(id, {resolve, reject, timer});
			try { (bulkLimit ? sendNativeData : sendNative)(encoded); }
			catch (error) { pending.delete(id); clearTimeout(timer); reject(error); }
		});
	}
	function sendPanelToolReply(id, payload) {
		const frame = value => JSON.stringify({
			capability: CAPABILITY, id, type: 'minerva.panelTool.reply', payload: value
		});
		let encoded;
		try {
			encoded = frame(payload);
		} catch {
			encoded = frame({status: 'failed'});
		}
		const size = new TextEncoder().encode(encoded).length;
		sendNative(size > CONTROL_BYTES ? frame({status: 'oversize', size}) : encoded);
	}
	function publishPanelToolCatalog() {
		if (panelToolCatalogQueued) return;
		panelToolCatalogQueued = true;
		queueMicrotask(() => {
			panelToolCatalogQueued = false;
			const revision = ++panelToolCatalogRevision;
			const frame = tools => JSON.stringify({capability: CAPABILITY, id: '',
				type: 'minerva.panelTool.catalog', payload: {revision, tools}});
			const encoded = frame([...panelToolHandlers.keys()]);
			sendNative(new TextEncoder().encode(encoded).length <= CONTROL_BYTES ? encoded : frame([]));
		});
	}
	// Minerva Bridge -- allows webview panels to call MCP tools
	window.minerva = {
		document: {
			snapshot: () => request('minerva.document.snapshot'),
			replace: (text, version) => request('minerva.document.edit', {text, version}, true),
			onChanged: function(callback) {
				documentListeners.add(callback);
				return () => documentListeners.delete(callback);
			},
		},
		_dispatchDocumentChanged: function(snapshot) {
			for (const callback of documentListeners) {
				try { callback(snapshot); } catch (error) { console.error('Document change handler failed:', error); }
			}
		},
		_selectionForCopy: function(requestId) {
			const field = document.activeElement;
			if (field?.matches('input[type=password]')) return;
			const text = typeof field?.selectionStart === 'number'
				? field.value.slice(field.selectionStart, field.selectionEnd)
				: window.getSelection()?.toString() || '';
			if (text) request('minerva.clipboard.selection', {request_id: requestId, text})
				.catch(error => window.minerva._dispatchIPCError(error));
		},
		// Call any MCP tool: minerva.call('minerva_get_note', {note_id: 'note-id'})
		call: function(toolName, args) {
			return request('minerva.call', {tool: toolName, arguments: args || {}});
		},
		registerPanelTool: function(name, handler) {
			if (typeof name !== 'string' || !name || typeof handler !== 'function') {
				throw new TypeError('registerPanelTool needs a tool name and function');
			}
			panelToolHandlers.set(name, handler);
			publishPanelToolCatalog();
			return () => {
				if (panelToolHandlers.get(name) === handler) {
					panelToolHandlers.delete(name);
					publishPanelToolCatalog();
				}
			};
		},
		_dispatchPanelTool: async function({id, tool, args}) {
			const handler = panelToolHandlers.get(tool);
			if (!handler) {
				sendPanelToolReply(id, {status: 'missing'});
				return;
			}
			let result;
			try {
				result = await handler(args);
			} catch {
				sendPanelToolReply(id, {status: 'failed'});
				return;
			}
			sendPanelToolReply(id, {status: 'ok', result});
		},
		pickFolder: function(options) {
			if (options && (typeof options !== 'object' || Array.isArray(options))) {
				return Promise.reject(new Error('pickFolder options must be an object'));
			}
			return request('minerva.pickFolder', options || {});
		},
		dictation: {
			start: function(event) {
				if (!(event instanceof Event) || event.isTrusted !== true || event.type !== 'click' || navigator.userActivation?.isActive !== true) {
					return Promise.reject(new Error('Press Dictate to start recording.'));
				}
				return request('minerva.dictation', {action: 'start'});
			},
			finish: (requestId) => request('minerva.dictation', {action: 'finish', request_id: requestId}),
			cancel: (requestId) => request('minerva.dictation', {action: 'cancel', request_id: requestId}),
			status: (requestId) => request('minerva.dictation', {action: 'status', request_id: requestId}),
		},

		// Convenience: create a note
		createNote: function(title, content, thread) {
			return this.call('minerva_create_note', { title: title, content: content, thread_name: thread || 'default' });
		},

		// Plugin IPC -- sends through the native CEF bridge to the Minerva broker
		pluginIPC: async function(messageType, payload, {bulk = false} = {}) {
			if (new TextEncoder().encode(messageType).length > 1024) throw new Error('IPC message type too long');
			return request(messageType, payload, bulk === true);
		},

		onIPCError: function(callback) {
			window._minervaIPCErrorHandlers = window._minervaIPCErrorHandlers || [];
			window._minervaIPCErrorHandlers.push(callback);
		},
		_dispatchIPCError: function(error) {
			console.error('Minerva IPC delivery failed:', error);
			for (const callback of (window._minervaIPCErrorHandlers || [])) {
				try { callback(error); } catch (e) { console.error(e); }
			}
		},

		// Register handler for plugin events pushed from Minerva
		onPluginEvent: function(callback) {
			window._minervaPluginEventHandlers = window._minervaPluginEventHandlers || [];
			window._minervaPluginEventHandlers.push(callback);
		},

		// Register handler for plugin state pushed from Minerva
		onPluginState: function(callback) {
			window._minervaPluginStateHandlers = window._minervaPluginStateHandlers || [];
			window._minervaPluginStateHandlers.push(callback);
		},

		// Called by Minerva (evaluate_javascript) to deliver IPC response
		_ipcReply: function(result) {
			var item = pending.get(result.id);
			if (!item) return;
			pending.delete(result.id); clearTimeout(item.timer);
			if (result.success) item.resolve(result.result);
			else {
				var error = new Error(result.error_message || result.error || 'IPC error');
				if (result.error_code) error.code = result.error_code;
				item.reject(error);
			}
		},

		// Called by Minerva (evaluate_javascript) to push plugin event
		_dispatchPluginEvent: function(eventName, payload) {
			var handlers = window._minervaPluginEventHandlers || [];
			for (var i = 0; i < handlers.length; i++) {
				try { handlers[i](eventName, payload); } catch(e) { console.error('Plugin event handler error:', e); }
			}
		},

		// Called by Minerva (evaluate_javascript) to push plugin state
		_dispatchPluginState: function(state) {
			var handlers = window._minervaPluginStateHandlers || [];
			for (var i = 0; i < handlers.length; i++) {
				try { handlers[i](state); } catch(e) { console.error('Plugin state handler error:', e); }
			}
		}
	};
	if (window.__MINERVA_PANEL?.plugin_id) publishPanelToolCatalog();
	window.addEventListener?.('keydown', function(event) {
		if (!window.__MINERVA_PANEL?.paired_document || event.altKey || !(event.ctrlKey || event.metaKey)) return;
		const key = event.key.toLowerCase();
		if (key !== 'z' && key !== 'y') return;
		const target = event.composedPath()[0];
		if (target?.isContentEditable || target?.matches?.('textarea, input:not([type=button]):not([type=checkbox]):not([type=radio])')) return;
		event.preventDefault();
		event.stopImmediatePropagation();
		if (!event.repeat) request('minerva.document.history', {redo: event.shiftKey || key === 'y'})
			.catch(error => window.minerva._dispatchIPCError(error));
	}, true);

	console.log('[Minerva Bridge] Loaded -- window.minerva.call() / pluginIPC() available');
})();
</script>
"""
