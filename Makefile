BIN := build/gemini-bypass-helper

.PHONY: build test install uninstall clean

build: $(BIN)

$(BIN): src/main.swift
	@mkdir -p build
	swiftc -O src/main.swift -o $(BIN)

test: build
	printf '%s\n' \
	  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' \
	  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
	  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"run_command","arguments":{"command":"echo ok"}}}' \
	  | $(BIN) | head -3

install: build
	./scripts/install.sh

uninstall:
	./scripts/uninstall.sh

clean:
	rm -rf build
