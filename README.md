# FoodExpress — практическая работа по базам данных

Студент: **Лисанов Александр**. Схема PostgreSQL: `lisanov_food`.

## Итоговая модель

Файл `14_strict_3nf.sql` отделяет нормализованные таблицы от SQL-интерфейса.
Комиссия, итог и статус оплаты заказа, сумма попытки оплаты и автор отзыва
вычисляются в представлениях. В базовых таблицах их независимые копии отсутствуют.
Исходные имена `"order"`, `payment`, `review` сохранены для чтения и записи.

Обоснование 3НФ и ограничений — в [db/constraints.md](db/constraints.md),
результаты проверок — в [db/tests.md](db/tests.md). Прямой FK отзыва к клиенту
из исходной ERD заменён связью через заказ; это отдельное расхождение
с буквальным пунктом FOOD-101 о всех исходных FK.

**Проверено 6 декабря 2026 года:** 41 SQL-сценарий и 14 нативных проверок
прошли. Новый архив PostgreSQL 18.6 восстановлен в отдельную базу;
все исходные данные сохранены. Проверен отдельный вход под `inspector`.

## Состав работы

Обязательные файлы по [условиям приёмки](docs/acceptance.md):

| Файлы | Назначение |
|---|---|
| `db/schema/01_*.sql` — `db/schema/14_*.sql` | Создание схемы, ограничений, процедур, функций, триггеров и представлений |
| [db/schema/grants.sql](db/schema/grants.sql) | Пользователь `inspector` и права доступа |
| [db/constraints.md](db/constraints.md) | Обоснование ограничений и решений по нормализации |
| [db/tests.md](db/tests.md) | Протокол проверок и команды проверки под `inspector` |
| [db/foodexpress_lisanov.backup](db/foodexpress_lisanov.backup) | Архив схемы и данных в формате `pg_dump -Fc` |

В `docs/` сохранены условия задания: [задачи FOOD-101–110](docs/backlog.md),
[бизнес-правила](docs/company-rules.md), [концептуальная ERD](docs/erd.md)
и [условия приёмки](docs/acceptance.md). Они объясняют ссылки на BR и FOOD
в SQL и обоснованиях. Этот README содержит порядок запуска; `.gitignore`
исключает служебные файлы macOS и временные материалы разработки.

Учебные примеры и шаблоны, упомянутые в комментариях SQL, доступны в
[исходном репозитории преподавателя](https://github.com/NKhashchanov/total_designing_db_2026/tree/94fad92fb401c95c5b85faf91eb35ed27dc3b34d).
Для выполнения SQL они не нужны.

В [исходной вводной инструкции](https://github.com/NKhashchanov/total_designing_db_2026/blob/94fad92fb401c95c5b85faf91eb35ed27dc3b34d/docs/onboarding.md)
`company-rules.md` назван источником истины для бизнес-правил. Поэтому
расхождения примеров с BR отмечены отдельно в протоколе. При повторной
проверке ветка `main` преподавателя всё ещё указывала на эту версию задания.

## Восстановление архива

Используйте утилиты PostgreSQL **18**. Факты создания и контрольного
восстановления текущего архива фиксируются в `db/tests.md`; другие версии
не проверялись.
Команды выполняются из корня репозитория в новую проверочную базу.
Пользователь администратора должен иметь права создавать базу, расширение,
роль и выдавать права. Ниже указан `aleksandr`; на другом компьютере замените
его своим пользователем PostgreSQL.

На Mac с Homebrew путь к утилитам можно добавить командой
`export PATH="$(brew --prefix postgresql@18)/bin:$PATH"`.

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

Если база `foodexpress_final_restore_check` уже существует, укажите другое новое имя
и используйте его также при подключении по инструкции из `db/tests.md`.
Схема `exts` и расширение `uuid-ossp` — внешняя предпосылка по BR-13.3:
архив содержит только `lisanov_food`. Права выдаются отдельным `grants.sql`.
Учебные данные подключения: `inspector`, пароль `NetoSQL2025` (FOOD-109).
Проверочные запросы приведены в [db/tests.md](db/tests.md).

**После восстановления обновлённого архива файлы 01–14 выполнять не нужно.**

## Создание базы из SQL

Это альтернативный способ установки в пустую базу:

1. Подготовить `exts` и `uuid-ossp`, как в примере выше.
2. Выполнить целиком файлы `db/schema/01_*.sql` — `14_*.sql` по порядку,
   останавливаясь при первой ошибке. В DBeaver использовать выполнение скрипта.
3. Выполнить `db/schema/grants.sql` администратором.
4. Подключиться под `inspector` и выполнить
   `CALL lisanov_food.insert_test_data(10);`.

Файлы 01–12 создают промежуточную структуру, 13 удаляет дублируемые сумму
оплаты и автора отзыва, 14 завершает нормализацию и обновляет зависимый SQL.
Для установки из исходников обязательны все 14 файлов по порядку.
Если в существующей базе уже применены 01–13, выполняются только файл 14
и затем `grants.sql`; предварительно сохраните резервную копию этой базы.

В итоговой модели 12 базовых таблиц и 8 ENUM. Заказы, попытки оплаты и отзывы
хранятся в `order_data`, `payment_data`, `review_data`. Представления
`"order"`, `payment`, `review` предоставляют привычные поля и поддерживают
SELECT/INSERT/UPDATE/DELETE/RETURNING. Для чтения также доступны
`order_details`, `payment_details`, `review_details`.

`TRUNCATE` и `ON CONFLICT` к этим представлениям неприменимы, внешний ключ
также нельзя направить на представление. Для общей очистки используется
`CALL lisanov_food.erase_test_data();`. Внутренние функции и физические FK
работают с базовыми таблицами. Подробнее — [обоснование](db/constraints.md).
