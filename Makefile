APP_NAME    ?= MakeRunner
CONFIG      ?= release
# Подпись: «-» — локальная (ad-hoc). Для публикации: SIGN_ID="Developer ID Application: …"
SIGN_ID     ?= -
APP_BUNDLE  := build/$(APP_NAME).app
ICONSET     := build/AppIcon.iconset
ICNS        := build/AppIcon.icns
INSTALL_DIR ?= $(HOME)/Applications
LSREGISTER  := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

.DEFAULT_GOAL := help
.PHONY: help build app run install clean

##@ Разработка

help: ## Показать список целей
	@grep -E '^[a-zA-Z_-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-10s %s\n", $$1, $$2}'

build: ## Скомпилировать исполняемый файл (swift build)
	swift build -c $(CONFIG)

# Иконка .icns из PNG 1024×1024 (sips и iconutil есть в любой macOS)
$(ICNS): Resources/AppIcon.png
	rm -rf "$(ICONSET)"
	mkdir -p "$(ICONSET)"
	for s in 16 32 128 256 512; do \
	  sips -z $$s $$s "$<" --out "$(ICONSET)/icon_$${s}x$${s}.png" >/dev/null; \
	  d=$$((s * 2)); sips -z $$d $$d "$<" --out "$(ICONSET)/icon_$${s}x$${s}@2x.png" >/dev/null; \
	done
	iconutil -c icns "$(ICONSET)" -o "$@"

# Собирает .app с Info.plist, чтобы Finder предлагал MakeRunner в «Открыть с помощью»
app: build $(ICNS) ## Собрать MakeRunner.app в папке build/
	rm -rf "$(APP_BUNDLE)"
	mkdir -p "$(APP_BUNDLE)/Contents/MacOS" "$(APP_BUNDLE)/Contents/Resources"
	cp "$$(swift build -c $(CONFIG) --show-bin-path)/$(APP_NAME)" "$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)"
	cp Resources/Info.plist "$(APP_BUNDLE)/Contents/Info.plist"
	cp "$(ICNS)" "$(APP_BUNDLE)/Contents/Resources/AppIcon.icns"
	cp -R Resources/en.lproj Resources/ru.lproj "$(APP_BUNDLE)/Contents/Resources/"
	codesign --force --sign "$(SIGN_ID)" "$(APP_BUNDLE)"
	@echo "Готово: $(APP_BUNDLE)"

# Из самого MakeRunner (переменная MAKERUNNER=1) приложение не перезапускаем: оно закрыло бы само себя
run: app ## Собрать и открыть приложение с примером Makefile
	@if [ -z "$$MAKERUNNER" ]; then pkill -x "$(APP_NAME)" || true; fi
	open -n -a "$(abspath $(APP_BUNDLE))" "Examples/Makefile"

##@ Установка

install: app ## Установить в ~/Applications (INSTALL_DIR=...)
	mkdir -p "$(INSTALL_DIR)"
	rm -rf "$(INSTALL_DIR)/$(APP_NAME).app"
	cp -R "$(APP_BUNDLE)" "$(INSTALL_DIR)/"
	"$(LSREGISTER)" -u "$(abspath $(APP_BUNDLE))" || true
	"$(LSREGISTER)" -f "$(INSTALL_DIR)/$(APP_NAME).app"
	@echo "Установлено в $(INSTALL_DIR)"

clean: ## Удалить результаты сборки
	rm -rf .build build
