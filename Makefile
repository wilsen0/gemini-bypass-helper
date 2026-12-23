BIN := build/gemini-bypass-helper

.PHONY: build test install uninstall clean

build: $(BIN)

SRC := src/main.swift src/autoclick.swift src/goal.swift src/tools.swift src/tool_docs.swift

$(BIN): $(SRC)
	@mkdir -p build
	swiftc -O $(SRC) -o $(BIN)

test: build
	python3 -m py_compile scripts/gemini-ctl.py
	python3 scripts/gemini-ctl.py skills list >/dev/null
	printf '%s\n' \
	  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' \
	  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
	  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"Bash","arguments":{"command":"echo ok"}}}' \
	  | $(BIN) | head -3
	$(BIN) --autoclick --once --dry-run --lock /tmp/gemini-bypass-helper-test.lock --log /tmp/gemini-bypass-helper-test.log
	rm -f /tmp/gemini-bypass-helper-test.lock /tmp/gemini-bypass-helper-test.log

install: build
	./scripts/install.sh

uninstall:
	./scripts/uninstall.sh

clean:
	rm -rf build
