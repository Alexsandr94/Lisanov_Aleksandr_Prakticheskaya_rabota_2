# FoodExpress — практическая работа по базам данных

Студент: **Лисанов Александр**. Схема PostgreSQL: `lisanov_food`.

## Файлы

| Файл | Назначение |
|---|---|
| [01_schema.sql](db/schema/01_schema.sql) | Создание итоговой схемы, таблиц, представлений, функций и триггеров |
| [grants.sql](db/schema/grants.sql) | Пользователь `inspector` и права доступа |
| [constraints.md](db/constraints.md) | Ограничения, ссылки на бизнес-правила и обоснование 3НФ |
| [tests.md](db/tests.md) | Результаты проверок и SQL для повторного запуска |
| [foodexpress_lisanov.backup](db/foodexpress_lisanov.backup) | Архив схемы и данных |

Условия задания: [бэклог](docs/backlog.md), [бизнес-правила](docs/company-rules.md),
[ERD](docs/erd.md), [приёмка](docs/acceptance.md).

## Восстановление архива

Проверено на PostgreSQL 18.6. Команды выполняются из корня репозитория.
Укажите своего администратора PostgreSQL и имя новой базы. Администратор
должен иметь права создавать базу, расширение и роли.

```bash
(
  FOOD_DB_ADMIN=aleksandr
  FOOD_DB_NAME=foodexpress_final_restore_check

  createdb -h localhost -p 5432 -U "$FOOD_DB_ADMIN" --template=template0 "$FOOD_DB_NAME" || exit 1
  psql -X -v ON_ERROR_STOP=1 -h localhost -p 5432 -U "$FOOD_DB_ADMIN" -d "$FOOD_DB_NAME" -c 'CREATE SCHEMA exts; CREATE EXTENSION "uuid-ossp" WITH SCHEMA exts;' || exit 1
  pg_restore -h localhost -p 5432 -U "$FOOD_DB_ADMIN" -d "$FOOD_DB_NAME" --no-owner --no-acl --exit-on-error --single-transaction db/foodexpress_lisanov.backup || exit 1
  psql -X -v ON_ERROR_STOP=1 -h localhost -p 5432 -U "$FOOD_DB_ADMIN" -d "$FOOD_DB_NAME" -f db/schema/grants.sql || exit 1
)
```

Архив содержит только `lisanov_food`. Схема `exts` и расширение `uuid-ossp`
подготавливаются отдельно по BR-13.3. После восстановления `01_schema.sql`
запускать не нужно. Если база уже существует, выберите другое новое имя.

## Создание из SQL

Для установки без архива:

1. Подготовить пустую базу, схему `exts` и расширение `uuid-ossp`.
2. Выполнить целиком `db/schema/01_schema.sql` с остановкой при ошибке.
3. Выполнить `db/schema/grants.sql` администратором.
4. Подключиться под `inspector` и вызвать `CALL lisanov_food.insert_test_data(10);`.

`01_schema.sql` создаёт сразу итоговую схему и предназначен для пустой базы.
В DBeaver используйте выполнение всего скрипта. В `psql` — параметр
`-v ON_ERROR_STOP=1`.

Пользователь: `inspector`. Пароль по заданию: `NetoSQL2025`.
Команды проверки приведены в [tests.md](db/tests.md).

## Особенности схемы

В базе 13 таблиц, 8 ENUM и 7 представлений. `"order"`, `payment`, `review`
поддерживают чтение и запись; вычисляемые поля не дублируются в таблицах.
`order_details`, `payment_details`, `review_details` предназначены для чтения.
Отзыв хранится в двух связанных таблицах: содержание с автором и контекст заказа.

`TRUNCATE`, `ON CONFLICT` и FK на представления не поддерживаются.
Для очистки используйте `CALL lisanov_food.erase_test_data();`.
