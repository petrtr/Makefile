APP_NAME    ?= MakeRunner
CONFIG      ?= release
# Подпись: «-» — локальная (ad-hoc). Для публикации: SIGN_ID="Developer ID Application: …"
SIGN_ID     ?= -
# Архитектуры: пусто — только текущая; "arm64 x86_64" — универсальное приложение (нужен Xcode)
ARCHS       ?=
# Версия в Info.plist при выпуске (VERSION=1.0.0 BUILD_NUMBER=12); пусто — как в Resources/Info.plist
VERSION     ?=
BUILD_NUMBER ?=
APP_BUNDLE  := build/$(APP_NAME).app
ZIP         := build/$(APP_NAME).zip
ICONSET     := build/AppIcon.iconset
ICNS        := build/AppIcon.icns
INSTALL_DIR ?= $(HOME)/Applications
LSREGISTER  := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
PLISTBUDDY  := /usr/libexec/PlistBuddy
SWIFT_FLAGS := -c $(CONFIG) $(foreach a,$(ARCHS),--arch $(a))
# Подписи Developer ID нужны hardened runtime и метка времени, иначе Apple не примет приложение на нотаризацию
CODESIGN_FLAGS := $(if $(filter -,$(SIGN_ID)),,--options runtime --timestamp)

.DEFAULT_GOAL := help
.PHONY: help build test app zip notarize run install clean

##@ Разработка

help: ## Показать список целей
	@grep -E '^[a-zA-Z_-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-10s %s\n", $$1, $$2}'

build: ## Скомпилировать исполняемый файл (swift build)
	swift build $(SWIFT_FLAGS)

test: ## Запустить тесты (swift test; предупреждения — ошибки, как в CI)
	swift test -Xswiftc -warnings-as-errors

# Иконка .icns из PNG 1024×1024 (sips и iconutil есть в любой macOS)
# На macOS 27 у значков 16 и 32 pt в 1× появляется вторая рамка.
# Для этих размеров оставляем только 2×, из которых macOS сама получает 1×.
$(ICNS): Resources/AppIcon.png Makefile
	rm -rf "$(ICONSET)"
	mkdir -p "$(ICONSET)"
	for s in 16 32 128 256 512; do \
	  if [ "$$s" -ge 128 ]; then \
	    sips -z $$s $$s "$<" --out "$(ICONSET)/icon_$${s}x$${s}.png" >/dev/null; \
	  fi; \
	  d=$$((s * 2)); sips -z $$d $$d "$<" --out "$(ICONSET)/icon_$${s}x$${s}@2x.png" >/dev/null; \
	done
	iconutil -c icns "$(ICONSET)" -o "$@"

# Собирает .app с Info.plist, чтобы Finder предлагал MakeRunner в «Открыть с помощью»
app: build $(ICNS) ## Собрать MakeRunner.app в папке build/
	rm -rf "$(APP_BUNDLE)"
	mkdir -p "$(APP_BUNDLE)/Contents/MacOS" "$(APP_BUNDLE)/Contents/Resources"
	cp "$$(swift build $(SWIFT_FLAGS) --show-bin-path)/$(APP_NAME)" "$(APP_BUNDLE)/Contents/MacOS/$(APP_NAME)"
	cp Resources/Info.plist "$(APP_BUNDLE)/Contents/Info.plist"
	$(if $(VERSION),$(PLISTBUDDY) -c "Set :CFBundleShortVersionString $(VERSION)" "$(APP_BUNDLE)/Contents/Info.plist")
	$(if $(BUILD_NUMBER),$(PLISTBUDDY) -c "Set :CFBundleVersion $(BUILD_NUMBER)" "$(APP_BUNDLE)/Contents/Info.plist")
	cp "$(ICNS)" "$(APP_BUNDLE)/Contents/Resources/AppIcon.icns"
	cp -R Resources/en.lproj Resources/ru.lproj "$(APP_BUNDLE)/Contents/Resources/"
	codesign --force $(CODESIGN_FLAGS) --sign "$(SIGN_ID)" "$(APP_BUNDLE)"
	@echo "Готово: $(APP_BUNDLE)"

zip: app ## Упаковать приложение в build/MakeRunner.zip
	ditto -c -k --keepParent "$(APP_BUNDLE)" "$(ZIP).tmp"
	mv -f "$(ZIP).tmp" "$(ZIP)"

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

##@ Выпуск

# Нужны подпись Developer ID (SIGN_ID=...) и переменные окружения NOTARY_APPLE_ID, NOTARY_TEAM_ID
# и NOTARY_PASSWORD (пароль приложения, созданный на account.apple.com)
notarize: zip ## Нотаризовать в Apple и прикрепить билет (нужен Developer ID)
	@test "$(SIGN_ID)" != "-" || { echo 'Нужна подпись Developer ID: make notarize SIGN_ID="Developer ID Application: …"'; exit 1; }
	xcrun notarytool submit "$(ZIP)" --wait \
	  --apple-id "$$NOTARY_APPLE_ID" --team-id "$$NOTARY_TEAM_ID" --password "$$NOTARY_PASSWORD"
	xcrun stapler staple "$(APP_BUNDLE)"
	ditto -c -k --keepParent "$(APP_BUNDLE)" "$(ZIP).tmp"
	mv -f "$(ZIP).tmp" "$(ZIP)"
