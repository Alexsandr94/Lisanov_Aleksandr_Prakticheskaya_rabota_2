# FoodExpress · Практическая работа 2

Александр Лисанов · PostgreSQL · схема `lisanov_food`

[Задания](docs/backlog.md) · [Модель](docs/erd.md) · [Ограничения](db/constraints.md) · [Протокол проверки](db/tests.md)

## Восстановление архива

Проверено в PostgreSQL 18.6. Используйте утилиты версии 18 и отдельную пустую учебную БД. Команды запускаются из корня репозитория. При необходимости задайте PGHOST и PGPORT для своего экземпляра PostgreSQL. Владелец объектов архива — postgres. Роль inspector получает доступ после восстановления. Запустите grants.sql через psql. Для новой роли inspector дважды введите учебный пароль из [FOOD-109](docs/backlog.md#food-109-пользователь-inspector). Если роль уже существует, её пароль и параметры входа сохраняются.

В подготовленной БД уже должны быть схема exts и расширение uuid-ossp в ней (BR-13.3). Для самостоятельной проверки в новом кластере их один раз устанавливает администратор.

```bash
createdb -U postgres food_check
psql -X -v ON_ERROR_STOP=1 -U postgres -d food_check -c 'CREATE SCHEMA exts; CREATE EXTENSION "uuid-ossp" SCHEMA exts;'
```

Восстановите архив без тестовых данных и выдайте права.

```bash
pg_restore -e -1 -U postgres -d food_check db/foodexpress_lisanov.backup
psql -X -v ON_ERROR_STOP=1 -U postgres -d food_check -f db/schema/grants.sql
psql -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -U inspector -d food_check -f db/tests/check.sql
```

Если администратор использует другое имя, добавьте к pg_restore параметр `--no-owner` и укажите его роль в командах администратора. Для установки из исходников в отдельной пустой БД с exts замените только команду pg_restore следующей командой.

```bash
psql -X -v ON_ERROR_STOP=1 -U postgres -d food_check -f db/schema/01_schema.sql
```

## Работа с данными

После автоматической проверки тестовые изменения откатываются. Для ручной проверки выполните под inspector в учебной БД следующие команды.

```sql
CALL insert_test_data(10);
SELECT * FROM get_statistic();
CALL courier_salary();
SELECT * FROM how_much_money ORDER BY year_month;
```

Заказ и его позиции записываются в одной транзакции. Цену позиции фиксирует база. Комиссия и итог рассчитываются автоматически. Оплату можно добавить позже. В момент завершения доставки требуется успешный платёж.

Процедура erase_test_data очищает все 12 таблиц. Используйте её только в учебной базе.
