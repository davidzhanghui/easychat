.PHONY: help install-hooks static test test-server test-client build-server-linux build-libsignal generate-xcode build-macos build-ios-sim verify

GO_DIR := server
CLIENT_CORE_DIR := client/EasyChatCore
CLIENT_APP_DIR := client/EasyChatApp

help:
	@echo "EasyChat（轻聊）常用命令："
	@echo "  make install-hooks       启用 pre-commit / pre-push Git Hooks"
	@echo "  make static              运行全量静态守卫与分层依赖红线检查"
	@echo "  make test-server         运行 Go gofmt / go vet / go test -race"
	@echo "  make test-client         运行 Swift 零警告构建与 swift test"
	@echo "  make test                运行服务端与客户端全部测试"
	@echo "  make build-server-linux  交叉编译 linux/amd64 静态二进制 (CGO_ENABLED=0)"
	@echo "  make build-libsignal     下载/构建 libsignal v0.110.0 XCFramework"
	@echo "  make generate-xcode      使用 XcodeGen 生成 EasyChat.xcodeproj"
	@echo "  make build-macos         构建并签名 EasyChat-macOS (CODESIGN_IDENTITY 或 ad-hoc)"
	@echo "  make build-ios-sim       构建验证 EasyChat-iOS (iOS Simulator)"
	@echo "  make verify              交付前全量门禁 (static + test + build-server-linux)"

install-hooks:
	./scripts/install-hooks.sh

static:
	./scripts/static-guard.sh --all

test-server:
	@unformatted=$$(cd $(GO_DIR) && gofmt -l .); \
	if [ -n "$$unformatted" ]; then \
		echo "以下 Go 文件未格式化 (gofmt):"; \
		echo "$$unformatted"; \
		exit 1; \
	fi
	cd $(GO_DIR) && go vet ./...
	cd $(GO_DIR) && go test -race -count=1 -cover ./...

test-client:
	cd $(CLIENT_CORE_DIR) && swift build -Xswiftc -warnings-as-errors
	cd $(CLIENT_CORE_DIR) && swift test -Xswiftc -warnings-as-errors

test: test-server test-client

build-server-linux:
	mkdir -p $(GO_DIR)/bin
	cd $(GO_DIR) && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o bin/relayd-linux-amd64 ./cmd/relayd
	@ls -lh $(GO_DIR)/bin/relayd-linux-amd64

build-libsignal:
	./scripts/build-libsignal-xcframework.sh --ios-prebuilt

generate-xcode:
	cd $(CLIENT_APP_DIR) && xcodegen generate

build-macos:
	./scripts/build-macos-app.sh

build-ios-sim:
	./scripts/build-ios-sim.sh

verify: static test-server test-client build-server-linux
	@echo "✅ EasyChat 全量门禁通过"
