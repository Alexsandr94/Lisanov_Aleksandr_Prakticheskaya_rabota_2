# Протокол проверки FoodExpress

Студент: Лисанов Александр. Схема: `lisanov_food`.
Дата: 6 декабря 2026 года.

Требования: [FOOD-101–110](../docs/backlog.md),
[бизнес-правила](../docs/company-rules.md), [приёмка](../docs/acceptance.md).
Обоснование ограничений и 3НФ — в [constraints.md](constraints.md).

## Результаты

Установка из `01_schema.sql` с `grants.sql`: **64/64 SQL-сценария**
(PostgreSQL 18.7 / PGlite 0.5.17) и **14/14 проверок PostgreSQL 18.6** пройдены.
Проверки включают отдельный вход `inspector` и запись из нескольких соединений.

| Пункт | Результат |
|---|---|
| FOOD-101 | 13 таблиц, 8 ENUM, 18 FK, 21 пользовательский триггер, 7 представлений. Все 15 связей ERD реализованы физическими FK. |
| FOOD-102 | Два вызова `insert_test_data(10)`: 100 заказов, оплат, отзывов и блюд, 20 курьеров, 120 выплат. Суммы выплат соответствуют комиссиям и сохранённым коэффициентам. |
| FOOD-103 | Повторная очистка проходит; все таблицы пусты, объекты схемы сохранены. Новая генерация работает. |
| FOOD-104 | Блюдо добавляется с рейтингом NULL. Неверная цена, неизвестные ресторан и категория отклоняются. |
| FOOD-105 | Рейтинги совпадают со средними оценками. Добавление, изменение и удаление отзывов пересчитывают рейтинг; без отзывов он равен NULL. |
| FOOD-106 | Проверены пять выходных колонок, суммы, средние, самые покупаемые блюда и лучшие покупатели. |
| FOOD-107 | Зарплата совпадает с расчётом. Повторный вызов не дублирует выплаты и сохраняет применённый коэффициент. |
| FOOD-108 | Суммы, выплаты, прибыль и LAG совпадают с расчётом. Проверены пустой отчёт и пропуск месяца на границе года. |
| FOOD-109 | Отдельный вход по TCP с паролем `inspector`; функции, процедуры и запросы метаданных доступны. |
| FOOD-110 | Архив восстанавливается в пустую базу. Данные и определения объектов совпадают с проверенной схемой. |
| Ограничения | Неверные суммы, автор отзыва, объект оценки и повторная успешная оплата отклоняются. Неполные пары частей отзыва не сохраняются. |
| Представления | INSERT/UPDATE/DELETE/RETURNING работают, включая DEFAULT и немедленные проверки FK. Производные поля пересчитываются. |
| Одновременная запись | Обновление по устаревшей строке отклоняется с `40001`; первая запись сохраняется. Рейтинги совпадают с AVG отзывов. |

Архив проверен восстановлением в отдельную базу PostgreSQL 18.6.
Определения объектов совпали с установкой из SQL; строки всех 13 таблиц
и 7 представлений сохранены. Сценарий ниже выполнен под `inspector`,
после ROLLBACK исходные данные не изменились.

## Уточнения

- В примере добавления блюда указан рейтинг 4.5, но BR-9.7 требует NULL без отзывов. Реализовано правило BR-9.7.
- Заказ и его успешная оплата создаются в одной транзакции. Проверка выполняется к COMMIT.
- Для отзыва выбираются клиент и блюдо, связанные с его заказом (BR-9.2).
- В месяце без заказов историческая выплата сохраняется: прибыль может быть отрицательной по формуле FOOD-108.
- `"order"`, `payment`, `review` — представления. Ограничения их использования описаны в [constraints.md](constraints.md).

## Повторная проверка

После [восстановления](../README.md) и запуска `grants.sql`:

```bash
psql -X -v ON_ERROR_STOP=1 -h localhost -p 5432 \
  -U inspector -W -d foodexpress_final_restore_check
```

Пароль: `NetoSQL2025`. При другом имени базы замените его в команде.
Выполните SQL целиком. Изменения откатываются в конце; при ошибке выполните `ROLLBACK`.

```sql
SELECT current_database(), session_user, current_user;
SET search_path = lisanov_food, exts;
BEGIN;

CALL erase_test_data();
CALL erase_test_data();
CALL insert_test_data(10);
CALL insert_test_data(10);
SET CONSTRAINTS ALL IMMEDIATE;

DO $$
BEGIN
    IF (SELECT count(*) FROM "order") <> 100
       OR (SELECT count(*) FROM payment) <> 100
       OR (SELECT count(*) FROM review) <> 100
       OR (SELECT count(*) FROM product) <> 100
       OR (SELECT count(*) FROM courier_pay) <> 120 THEN
        RAISE EXCEPTION 'Генератор: неверное количество строк';
    END IF;
    IF EXISTS (
        SELECT 1 FROM "order" o
        LEFT JOIN payment p ON p.order_id = o.order_id
        GROUP BY o.order_id
        HAVING count(*) FILTER (WHERE p.status = 'успех') <> 1
    ) THEN
        RAISE EXCEPTION 'Заказ без ровно одной успешной оплаты';
    END IF;
END $$;

SELECT count(*) FROM payment p
JOIN "order" o ON p.order_id = o.order_id
WHERE p.amount != o.total_amount;

SELECT order_id, order_amount, commission, total_amount, pay_status
FROM "order" LIMIT 5;
SELECT * FROM get_statistic();
CALL courier_salary();
CALL courier_salary();
SELECT * FROM how_much_money ORDER BY year_month;

DO $$
DECLARE
    v_order record;
    v_product_id uuid;
    v_rating numeric;
BEGIN
    SELECT * INTO v_order FROM "order" ORDER BY order_id LIMIT 1;
    SELECT product_id INTO v_product_id
    FROM order_structure WHERE order_id = v_order.order_id LIMIT 1;
    DELETE FROM review
    WHERE entity_type = 'блюдо' AND entity_id = v_product_id;
    INSERT INTO review
        (review_id, client_id, review_timestamp, entity_id,
         entity_type, order_id, description, rating)
    VALUES
        (exts.uuid_generate_v4(), v_order.client_id, localtimestamp,
         v_product_id, 'блюдо', v_order.order_id, 'Тестовый отзыв', 5);
    SELECT rating INTO v_rating FROM product WHERE product_id = v_product_id;
    IF v_rating IS DISTINCT FROM 5 THEN
        RAISE EXCEPTION 'Рейтинг не пересчитан: %', v_rating;
    END IF;
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
```
