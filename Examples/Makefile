# Пример для проверки разбора целей

## Окружение: dev, stage или prod
ENV  ?= dev
## Порт локального сервера
PORT ?= 8080
VERSION := $(shell date +%Y%m%d)
SRCS = main.c \
	util.c \
	net.c
OBJS = $(SRCS:.c=.o)

include common.mk

.DEFAULT_GOAL := all
.PHONY: all test lint deploy serve greet wizard ask-number secret clean

##@ Проверки

all: lint test ## Проверить проект целиком

test: ## Запустить тесты
	@echo "Тесты для $(ENV)..."
	@sleep 1
	@echo "OK"

lint: ## Проверить стиль кода; нужен shellcheck
	@echo "Линтер: всё чисто"

##@ Выкладка

# Выкатить версию на сервер.
# Спросит подтверждение перед запуском.
deploy: test
	@read -p "Выкатить $(VERSION) в $(ENV)? [y/N] " ans; [ "$$ans" = y ]
	@echo "Выкатываю $(VERSION) в $(ENV)"

debug: ENV = dev

serve: ## Поднять сервер на $(PORT), остановка — «Стоп» или ⌘.
	@echo "Сервер на http://localhost:$(PORT) (папка $(CURDIR))"
	python3 -m http.server $(PORT)

##@ Ввод данных

greet: ## Спросить имя и поздороваться
	@printf "Как вас зовут? "; read name; echo "Привет, $${name:-незнакомец}!"

wizard: ## Несколько вопросов подряд, со значением по умолчанию
	@printf "Название проекта: "; read p; \
	printf "Версия [1.0]: "; read v; v=$${v:-1.0}; \
	echo "Создаю $${p} версии $${v}"

ask-number: ## Ввести число от 1 до 10, при ошибке спрашивает снова
	@while true; do \
	  printf "Число от 1 до 10: "; read n; \
	  case "$$n" in [1-9]|10) echo "Принято: $${n}"; break;; *) echo "«$${n}» не подходит, ещё раз";; esac; \
	done

secret: ## Ввести пароль без отображения на экране
	@printf "Пароль: "; stty -echo; read pw; stty echo; echo; \
	echo "Получен пароль длиной $${#pw} символов"

##@ Сборка

app: $(OBJS) ## Собрать программу из исходников
	@echo "Линкую $^"

# Учебное правило: «компилирует» любой .o без настоящих исходников.
%.o:
	@echo "Компилирую $@"

clean:
	rm -rf ./tmp *.o
