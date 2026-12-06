-- FOOD-101: независимые данные хранятся в таблицах; производные поля — в VIEW.
-- Выполняется один раз после 01..13. Все изменения атомарны.
-- После полного файла необходимо повторно выполнить grants.sql.

BEGIN;

DO $guard$
BEGIN
    IF to_regclass('lisanov_food.order_data') IS NOT NULL
       OR to_regclass('lisanov_food.payment_data') IS NOT NULL
       OR to_regclass('lisanov_food.review_data') IS NOT NULL
       OR NOT EXISTS (
           SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
           WHERE n.nspname = 'lisanov_food' AND c.relname = 'order' AND c.relkind = 'r'
       )
       OR EXISTS (
           SELECT 1 FROM information_schema.columns
           WHERE table_schema = 'lisanov_food'
             AND ((table_name = 'payment' AND column_name = 'amount')
                  OR (table_name = 'review' AND column_name = 'client_id'))
       ) THEN
        RAISE EXCEPTION 'FOOD-101: ожидается схема после 13_normalization.sql; миграция уже выполнена либо структура отличается'
            USING ERRCODE = '55000';
    END IF;
END;
$guard$;

LOCK TABLE lisanov_food."order", lisanov_food.payment, lisanov_food.review
    IN ACCESS EXCLUSIVE MODE;
SET CONSTRAINTS ALL IMMEDIATE;

-- Снимаем только известные зависимости. Неизвестные внешние VIEW
-- остановят миграцию; CASCADE не применяется.
DROP VIEW lisanov_food.how_much_money;
DROP VIEW lisanov_food.payment_details;
DROP VIEW lisanov_food.review_details;
DROP TRIGGER payment_10_refresh_order_status ON lisanov_food.payment;
DROP FUNCTION lisanov_food.refresh_order_pay_status();

ALTER TABLE lisanov_food."order" RENAME TO order_data;
ALTER TABLE lisanov_food.payment RENAME TO payment_data;
ALTER TABLE lisanov_food.review RENAME TO review_data;

-- Приведение сохраняет прежнюю точность итога и отклоняет переполнение при записи.
ALTER TABLE lisanov_food.order_data
    DROP CONSTRAINT order_total_amount_check,
    DROP COLUMN commission,
    DROP COLUMN total_amount,
    DROP COLUMN pay_status,
    ADD CONSTRAINT order_total_amount_check
        CHECK ((order_amount + round(order_amount * 0.10, 2))::numeric(14, 2) >= 1000);

COMMENT ON TABLE lisanov_food.order_data IS
    'Хранимые атрибуты заказа. Комиссия, итог и статус оплаты вычисляются представлением order.';
COMMENT ON TABLE lisanov_food.payment_data IS
    'Хранимые атрибуты попытки оплаты. Сумма определяется итогом связанного заказа (BR-8.4).';
COMMENT ON TABLE lisanov_food.review_data IS
    'Хранимые атрибуты отзыва. Автор определяется клиентом связанного заказа (BR-9.2).';

SET CONSTRAINTS ALL DEFERRED;

-- Все внутренние операции обращаются прямо к физическим таблицам.
-- Блокировки UPDATE с прежним значением сохраняют защиту от устаревших снимков.


CREATE OR REPLACE FUNCTION lisanov_food.prepare_order_structure_change()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_product_ids uuid[] := ARRAY[]::uuid[];
    v_order_ids uuid[] := ARRAY[]::uuid[];
    v_id uuid;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        v_product_ids := array_append(v_product_ids, OLD.product_id);
        v_order_ids := array_append(v_order_ids, OLD.order_id);
    END IF;
    IF TG_OP <> 'DELETE' THEN
        v_product_ids := array_append(v_product_ids, NEW.product_id);
        v_order_ids := array_append(v_order_ids, NEW.order_id);
    END IF;

    -- Сначала блюда, затем заказы; UUID внутри группы обрабатываются по порядку.
    FOR v_id IN
        SELECT DISTINCT x.id FROM unnest(v_product_ids) AS x(id) ORDER BY x.id
    LOOP
        UPDATE lisanov_food.product AS p
        SET restaurant_id = p.restaurant_id
        WHERE p.product_id = v_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Блюдо % не найдено в текущем снимке транзакции', v_id
                USING ERRCODE = '23503';
        END IF;
    END LOOP;

    FOR v_id IN
        SELECT DISTINCT x.id FROM unnest(v_order_ids) AS x(id) ORDER BY x.id
    LOOP
        UPDATE lisanov_food.order_data AS o
        SET order_amount = o.order_amount
        WHERE o.order_id = v_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Заказ % не найден в текущем снимке транзакции', v_id
                USING ERRCODE = '23503';
        END IF;
    END LOOP;

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION lisanov_food.check_order_consistency()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_order_ids uuid[] := ARRAY[]::uuid[];
    v_order_id uuid;
    v_restaurant_id uuid;
    v_order_amount numeric;
    v_item_count bigint;
    v_items_amount numeric;
    v_same_restaurant boolean;
BEGIN
    -- TRUNCATE не вызывает строковые триггеры. После очистки состава
    -- заказы тоже должны отсутствовать (например, при общей очистке БД).
    IF TG_OP = 'TRUNCATE' THEN
        IF EXISTS (SELECT 1 FROM lisanov_food.order_data) THEN
            RAISE EXCEPTION 'BR-7.14: нельзя очистить состав, оставив заказы без позиций'
                USING ERRCODE = '23514';
        END IF;
        RETURN NULL;
    END IF;

    -- Техническое обновление для блокировки не меняет проверяемые поля.
    -- Проверку фактической операции обеспечит триггер на составе заказа.
    IF TG_TABLE_NAME = 'order_data' THEN
        IF TG_OP = 'UPDATE' THEN
            IF OLD.order_id IS NOT DISTINCT FROM NEW.order_id
               AND OLD.restaurant_id IS NOT DISTINCT FROM NEW.restaurant_id
               AND OLD.order_amount IS NOT DISTINCT FROM NEW.order_amount THEN
                RETURN NULL;
            END IF;
        END IF;
    END IF;

    IF TG_OP <> 'INSERT' THEN
        v_order_ids := array_append(v_order_ids, OLD.order_id);
    END IF;
    IF TG_OP <> 'DELETE' THEN
        v_order_ids := array_append(v_order_ids, NEW.order_id);
    END IF;

    FOR v_order_id IN
        SELECT DISTINCT x.id FROM unnest(v_order_ids) AS x(id) ORDER BY x.id
    LOOP
        -- Читаем текущее состояние, а не снимок OLD/NEW отложенного события.
        SELECT o.restaurant_id, o.order_amount
        INTO v_restaurant_id, v_order_amount
        FROM lisanov_food.order_data AS o
        WHERE o.order_id = v_order_id;

        -- Заказ мог быть удалён после удаления всех его позиций.
        IF NOT FOUND THEN
            CONTINUE;
        END IF;

        SELECT count(*),
               COALESCE(round(sum(os.unit_price * os.quantity), 2), 0),
               COALESCE(bool_and(p.restaurant_id = v_restaurant_id), true)
        INTO v_item_count, v_items_amount, v_same_restaurant
        FROM lisanov_food.order_structure AS os
        JOIN lisanov_food.product AS p ON p.product_id = os.product_id
        WHERE os.order_id = v_order_id;

        IF v_item_count = 0 THEN
            RAISE EXCEPTION 'BR-7.14: заказ % должен содержать хотя бы одну позицию', v_order_id
                USING ERRCODE = '23514';
        END IF;

        IF NOT v_same_restaurant THEN
            RAISE EXCEPTION 'BR-7.3: все блюда заказа % должны принадлежать ресторану заказа', v_order_id
                USING ERRCODE = '23514';
        END IF;

        -- BR-7.10: сначала суммируем точные стоимости позиций,
        -- затем один раз округляем сумму заказа до копеек.
        IF v_order_amount IS DISTINCT FROM v_items_amount THEN
            RAISE EXCEPTION 'BR-7.10: сумма заказа % равна %, а стоимость позиций равна %',
                v_order_id, v_order_amount, v_items_amount
                USING ERRCODE = '23514';
        END IF;
    END LOOP;

    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION lisanov_food.check_product_restaurant()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
AS $$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM lisanov_food.product AS p
        JOIN lisanov_food.order_structure AS os ON os.product_id = p.product_id
        JOIN lisanov_food.order_data AS o ON o.order_id = os.order_id
        WHERE p.product_id = NEW.product_id
          AND p.restaurant_id <> o.restaurant_id
    ) THEN
        RAISE EXCEPTION 'BR-7.3: ресторан блюда % не совпадает с рестораном использующего его заказа',
            NEW.product_id
            USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION lisanov_food.prepare_payment_change()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_order_ids uuid[] := ARRAY[]::uuid[];
    v_order_id uuid;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        v_order_ids := array_append(v_order_ids, OLD.order_id);
    END IF;
    IF TG_OP <> 'DELETE' THEN
        v_order_ids := array_append(v_order_ids, NEW.order_id);
    END IF;

    FOR v_order_id IN
        SELECT DISTINCT x.id FROM unnest(v_order_ids) AS x(id) ORDER BY x.id
    LOOP
        UPDATE lisanov_food.order_data AS o
        SET order_amount = o.order_amount
        WHERE o.order_id = v_order_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Заказ % не найден в текущем снимке транзакции', v_order_id
                USING ERRCODE = '23503';
        END IF;
    END LOOP;

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

-- Успешная оплата обязательна к COMMIT; статус и сумма больше не дублируются.
CREATE OR REPLACE FUNCTION lisanov_food.check_payment_consistency()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_order_ids uuid[] := ARRAY[]::uuid[];
    v_order_id uuid;
    v_success_count bigint;
BEGIN
    IF TG_OP = 'TRUNCATE' THEN
        IF EXISTS (SELECT 1 FROM lisanov_food.order_data) THEN
            RAISE EXCEPTION 'BR-8.1: нельзя очистить оплаты, оставив заказы без успешной оплаты'
                USING ERRCODE = '23514';
        END IF;
        RETURN NULL;
    END IF;

    -- Смена суммы и техническая блокировка не меняют число успешных оплат.
    -- Изменения payment_data проверяются её собственным триггером.
    IF TG_TABLE_NAME = 'order_data' AND TG_OP = 'UPDATE' THEN
        IF OLD.order_id IS NOT DISTINCT FROM NEW.order_id THEN
            RETURN NULL;
        END IF;
    END IF;

    IF TG_OP <> 'INSERT' THEN
        v_order_ids := array_append(v_order_ids, OLD.order_id);
    END IF;
    IF TG_OP <> 'DELETE' THEN
        v_order_ids := array_append(v_order_ids, NEW.order_id);
    END IF;

    FOR v_order_id IN
        SELECT DISTINCT x.id FROM unnest(v_order_ids) AS x(id) ORDER BY x.id
    LOOP
        -- Удалить оплаты вместе с заказом в одной транзакции разрешено.
        IF NOT EXISTS (
            SELECT 1 FROM lisanov_food.order_data WHERE order_id = v_order_id
        ) THEN
            CONTINUE;
        END IF;

        SELECT count(*) INTO v_success_count
        FROM lisanov_food.payment_data
        WHERE order_id = v_order_id AND status = 'успех';
        IF v_success_count <> 1 THEN
            RAISE EXCEPTION 'BR-8.1: заказ % должен иметь ровно одну успешную оплату', v_order_id
                USING ERRCODE = '23514';
        END IF;
    END LOOP;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION lisanov_food.prepare_review_change()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_old_type lisanov_food.review_entity_type;
    v_new_type lisanov_food.review_entity_type;
    v_old_id uuid;
    v_new_id uuid;
    v_order_ids uuid[] := ARRAY[]::uuid[];
    v_target record;
    v_order_id uuid;
    v_found boolean;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        v_old_type := OLD.entity_type;
        v_old_id := OLD.entity_id;
        v_order_ids := array_append(v_order_ids, OLD.order_id);
    END IF;
    IF TG_OP <> 'DELETE' THEN
        v_new_type := NEW.entity_type;
        v_new_id := NEW.entity_id;
        v_order_ids := array_append(v_order_ids, NEW.order_id);
    END IF;

    -- Порядок значений enum: сначала «блюдо», затем «ресторан».
    FOR v_target IN
        SELECT DISTINCT x.entity_type, x.entity_id
        FROM (VALUES (v_old_type, v_old_id), (v_new_type, v_new_id))
             AS x(entity_type, entity_id)
        WHERE x.entity_type IN ('блюдо', 'ресторан')
        ORDER BY x.entity_type, x.entity_id
    LOOP
        IF v_target.entity_type = 'блюдо' THEN
            UPDATE lisanov_food.product AS p
            SET rating = p.rating
            WHERE p.product_id = v_target.entity_id;
            v_found := FOUND;
        ELSE
            UPDATE lisanov_food.restaurant AS r
            SET rating = r.rating
            WHERE r.restaurant_id = v_target.entity_id;
            v_found := FOUND;
        END IF;

        -- Новая цель должна существовать. Отсутствие старой цели
        -- разрешаем: её могли удалить вместе с позицией заказа раньше
        -- в этой же транзакции, а теперь удаляют/переносят сам отзыв.
        IF NOT v_found
           AND v_target.entity_type = v_new_type
           AND v_target.entity_id = v_new_id THEN
            RAISE EXCEPTION 'BR-9.2: объект отзыва % (%) не найден',
                v_target.entity_id, v_target.entity_type
                USING ERRCODE = '23503';
        END IF;
    END LOOP;

    FOR v_order_id IN
        SELECT DISTINCT x.id FROM unnest(v_order_ids) AS x(id) ORDER BY x.id
    LOOP
        UPDATE lisanov_food.order_data AS o
        SET order_amount = o.order_amount
        WHERE o.order_id = v_order_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'BR-9.2: заказ % не найден в текущем снимке транзакции', v_order_id
                USING ERRCODE = '23503';
        END IF;
    END LOOP;

    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION lisanov_food.check_review_consistency()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_order_ids uuid[] := ARRAY[]::uuid[];
    v_order_id uuid;
    v_review_id uuid;
BEGIN
    IF TG_TABLE_NAME = 'order_structure' AND TG_OP = 'UPDATE' THEN
        IF OLD.order_id IS NOT DISTINCT FROM NEW.order_id
           AND OLD.product_id IS NOT DISTINCT FROM NEW.product_id THEN
            RETURN NULL;
        END IF;
    END IF;

    IF TG_OP <> 'INSERT' THEN
        v_order_ids := array_append(v_order_ids, OLD.order_id);
    END IF;
    IF TG_OP <> 'DELETE' THEN
        v_order_ids := array_append(v_order_ids, NEW.order_id);
    END IF;

    FOR v_order_id IN
        SELECT DISTINCT x.id FROM unnest(v_order_ids) AS x(id) ORDER BY x.id
    LOOP
        SELECT r.review_id INTO v_review_id
        FROM lisanov_food.review_data AS r
        JOIN lisanov_food.order_data AS o ON o.order_id = r.order_id
        WHERE r.order_id = v_order_id
          AND (
              (r.entity_type = 'заказ' AND r.entity_id <> o.order_id)
              OR (r.entity_type = 'ресторан' AND r.entity_id <> o.restaurant_id)
              OR (r.entity_type = 'блюдо' AND NOT EXISTS (
                  SELECT 1
                  FROM lisanov_food.order_structure AS os
                  WHERE os.order_id = o.order_id
                    AND os.product_id = r.entity_id
              ))
          )
        ORDER BY r.review_id
        LIMIT 1;

        IF FOUND THEN
            RAISE EXCEPTION 'BR-9.2: отзыв % должен оценивать объект заказа %',
                v_review_id, v_order_id
                USING ERRCODE = '23514';
        END IF;
    END LOOP;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION lisanov_food.rating_change()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_old_type lisanov_food.review_entity_type;
    v_new_type lisanov_food.review_entity_type;
    v_old_id uuid;
    v_new_id uuid;
    v_target record;
    v_rating numeric;
BEGIN
    -- TRUNCATE не вызывает строковые триггеры I/U/D.
    -- При общей очистке всех таблиц эти UPDATE просто не найдут строк.
    IF TG_OP = 'TRUNCATE' THEN
        UPDATE lisanov_food.product SET rating = NULL WHERE rating IS NOT NULL;
        UPDATE lisanov_food.restaurant SET rating = NULL WHERE rating IS NOT NULL;
        RETURN NULL;
    END IF;

    IF TG_OP <> 'INSERT' THEN
        v_old_type := OLD.entity_type;
        v_old_id := OLD.entity_id;
    END IF;
    IF TG_OP <> 'DELETE' THEN
        v_new_type := NEW.entity_type;
        v_new_id := NEW.entity_id;
    END IF;

    FOR v_target IN
        SELECT DISTINCT x.entity_type, x.entity_id
        FROM (VALUES (v_old_type, v_old_id), (v_new_type, v_new_id))
             AS x(entity_type, entity_id)
        WHERE x.entity_type IN ('блюдо', 'ресторан')
        ORDER BY x.entity_type, x.entity_id
    LOOP
        -- Без отзывов AVG возвращает NULL: не заменяем его нулём.
        SELECT round(avg(r.rating), 2) INTO v_rating
        FROM lisanov_food.review_data AS r
        WHERE r.entity_type = v_target.entity_type
          AND r.entity_id = v_target.entity_id;

        IF v_target.entity_type = 'блюдо' THEN
            UPDATE lisanov_food.product
            SET rating = v_rating
            WHERE product_id = v_target.entity_id
              AND rating IS DISTINCT FROM v_rating;
        ELSE
            UPDATE lisanov_food.restaurant
            SET rating = v_rating
            WHERE restaurant_id = v_target.entity_id
              AND rating IS DISTINCT FROM v_rating;
        END IF;
    END LOOP;

    -- У отзыва на заказ нет агрегата. AFTER-триггер не изменяет review
    -- и не вызывает себя повторно; возвращаемое значение игнорируется.
    RETURN NULL;
END;
$$;

-- FOOD-103: TRUNCATE применяется к физическим таблицам одной командой.

CREATE OR REPLACE PROCEDURE lisanov_food.erase_test_data()
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
AS $$
BEGIN
    -- Все связанные таблицы очищаются одной командой. CASCADE не нужен:
    -- посторонние таблицы вне проекта не включаются в очистку автоматически.
    TRUNCATE TABLE
        lisanov_food.review_data,
        lisanov_food.payment_data,
        lisanov_food.order_structure,
        lisanov_food.order_data,
        lisanov_food.courier_pay,
        lisanov_food.product,
        lisanov_food.restaurant,
        lisanov_food.courier,
        lisanov_food.client_address,
        lisanov_food.client,
        lisanov_food.product_category,
        lisanov_food.address;
END;
$$;

-- FOOD-102: распределение и история сохраняются; генератор пишет независимые атрибуты.

CREATE OR REPLACE PROCEDURE lisanov_food.insert_test_data(value integer)
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_clients uuid[] := ARRAY[]::uuid[];
    v_couriers uuid[] := ARRAY[]::uuid[];
    v_categories uuid[] := ARRAY[]::uuid[];
    v_addresses uuid[] := ARRAY[]::uuid[];
    v_restaurants uuid[] := ARRAY[]::uuid[];
    v_products uuid[] := ARRAY[]::uuid[];
    v_prices numeric[] := ARRAY[]::numeric[];

    v_restaurant_statuses lisanov_food.restaurant_status[] :=
        enum_range(NULL::lisanov_food.restaurant_status);
    v_product_statuses lisanov_food.product_status[] :=
        enum_range(NULL::lisanov_food.product_status);
    v_courier_statuses lisanov_food.courier_status[] :=
        enum_range(NULL::lisanov_food.courier_status);
    v_order_statuses lisanov_food.order_status[] :=
        enum_range(NULL::lisanov_food.order_status);
    v_payment_statuses lisanov_food.payment_status[] :=
        enum_range(NULL::lisanov_food.payment_status);
    v_payment_types lisanov_food.payment_type[] :=
        enum_range(NULL::lisanov_food.payment_type);
    v_review_types lisanov_food.review_entity_type[] :=
        enum_range(NULL::lisanov_food.review_entity_type);

    v_now timestamp := localtimestamp;
    v_first_month timestamp := date_trunc('month', localtimestamp) - interval '5 months';
    -- Пересечение шести календарных месяцев и последних 180 дней.
    v_start timestamp := greatest(v_first_month, v_now - interval '180 days');
    v_batch text := replace(exts.uuid_generate_v4()::text, '-', '');
    v_id uuid;
    v_order_id uuid;
    v_entity_id uuid;
    v_price numeric;
    v_courier_status lisanov_food.courier_status;
    v_order_status lisanov_food.order_status;
    v_review_type lisanov_food.review_entity_type;
    v_order_time timestamp;
    v_delivery_time timestamp;
    v_review_start timestamp;
    v_order_amount numeric;
    v_month timestamp;
    v_item_ids uuid[];
    v_item_prices numeric[];
    v_quantities numeric[];
    v_item_count integer;
    v_offset integer;
    v_client_index integer;
    v_restaurant_index integer;
    v_product_index integer;
    v_i integer;
    v_j integer;
    v_m integer;
BEGIN
    -- Поведение для значений вне области задачи задаём явно.
    IF value IS NULL OR value <= 0 THEN
        RAISE EXCEPTION 'insert_test_data: value должен быть положительным целым числом'
            USING ERRCODE = '22023';
    END IF;
    IF value > 2147483647 / 5 THEN
        RAISE EXCEPTION 'insert_test_data: value слишком велик для расчёта 5 * value'
            USING ERRCODE = '22023';
    END IF;

    -- n клиентов. Проверка конфликта гарантирует уникальность телефонов
    -- также при повторном вызове. Логин содержит полный UUID клиента.
    FOR v_i IN 1..value LOOP
        LOOP
            v_id := exts.uuid_generate_v4();
            INSERT INTO lisanov_food.client (client_id, login, password, phone_number)
            VALUES (
                v_id,
                'client_' || v_id::text,
                md5(random()::text),
                '+' || (70000000000::bigint + floor(random() * 10000000000)::bigint)::text
            )
            ON CONFLICT DO NOTHING;
            EXIT WHEN FOUND;
        END LOOP;
        v_clients := array_append(v_clients, v_id);

        INSERT INTO lisanov_food.product_category (product_category_name)
        VALUES ('Категория ' || v_i || ' ' || substring(md5(random()::text), 1, 8))
        RETURNING product_category_id INTO v_id;
        v_categories := array_append(v_categories, v_id);

        v_courier_status := v_courier_statuses[
            1 + floor(random() * cardinality(v_courier_statuses))::integer
        ];
        -- BR-6.6: даже для n=1 гарантирован хотя бы один работающий курьер.
        IF v_i = 1 THEN
            v_courier_status := v_courier_statuses[
                array_position(v_courier_statuses, 'свободен'::lisanov_food.courier_status)
            ];
        END IF;

        INSERT INTO lisanov_food.courier
            (fio, phone_number, status, hire_date, dismissal_date, coefficient)
        VALUES (
            'Курьер ' || v_i || ' ' || substring(md5(random()::text), 1, 12),
            '+' || (70000000000::bigint + floor(random() * 10000000000)::bigint)::text,
            v_courier_status,
            v_start::date,
            CASE WHEN v_courier_status = 'уволен' THEN v_now::date ELSE NULL END,
            0.10
        )
        RETURNING courier_id INTO v_id;
        v_couriers := array_append(v_couriers, v_id);
    END LOOP;

    -- Первые n адресов принадлежат ресторанам, следующие 4*n — клиентам.
    -- Имя улицы с UUID партии исключает повтор адреса между партиями.
    FOR v_i IN 1..(5 * value) LOOP
        INSERT INTO lisanov_food.address (street, house_number, apartment_office)
        VALUES (
            'Тестовая ' || v_batch || '_' || v_i,
            (1 + floor(random() * 200)::integer)::text,
            CASE WHEN random() < 0.25 THEN NULL
                 ELSE (1 + floor(random() * 500)::integer)::text END
        )
        RETURNING address_id INTO v_id;
        v_addresses := array_append(v_addresses, v_id);
    END LOOP;

    FOR v_i IN 1..value LOOP
        -- По четыре адреса каждому клиенту; все 4*n адресов используются.
        FOR v_j IN 1..4 LOOP
            INSERT INTO lisanov_food.client_address (client_id, address_id)
            VALUES (v_clients[v_i], v_addresses[value + (v_i - 1) * 4 + v_j]);
        END LOOP;

        INSERT INTO lisanov_food.restaurant
            (restaurant_name, address_id, description, work_start, work_end,
             company_details, rating, status)
        VALUES (
            'Ресторан ' || v_i || ' ' || substring(md5(random()::text), 1, 12),
            v_addresses[v_i],
            'Описание тестового ресторана ' || v_i,
            time '08:00' + floor(random() * 4)::integer * interval '1 hour',
            time '18:00' + floor(random() * 4)::integer * interval '1 hour',
            'Тестовые реквизиты ' || v_batch || '_' || v_i,
            NULL,
            v_restaurant_statuses[
                1 + floor(random() * cardinality(v_restaurant_statuses))::integer
            ]
        )
        RETURNING restaurant_id INTO v_id;
        v_restaurants := array_append(v_restaurants, v_id);
    END LOOP;

    -- По пять блюд на ресторан, подряд в массиве: 1..5, 6..10 и т. д.
    FOR v_i IN 1..(5 * value) LOOP
        v_restaurant_index := (v_i - 1) / 5 + 1;
        -- Минимальная цена 2000 и количество от 0.5 гарантируют
        -- заказ от 1000 без комиссии, а значит выполнение BR-7.11.
        v_price := round((2000 + random() * 3000)::numeric, 2);
        INSERT INTO lisanov_food.product
            (product_name, product_category_id, price, restaurant_id,
             photo_url, rating, status, description)
        VALUES (
            'Блюдо ' || v_i || ' ' || substring(md5(random()::text), 1, 12),
            v_categories[1 + floor(random() * value)::integer],
            v_price,
            v_restaurants[v_restaurant_index],
            CASE WHEN random() < 0.25 THEN NULL
                 ELSE 'https://example.invalid/product/' || v_batch || '/' || v_i || '.jpg' END,
            NULL,
            v_product_statuses[1 + floor(random() * cardinality(v_product_statuses))::integer],
            'Описание тестового блюда ' || v_i
        )
        RETURNING product_id INTO v_id;
        v_products := array_append(v_products, v_id);
        v_prices := array_append(v_prices, v_price);
    END LOOP;

    FOR v_i IN 1..(5 * value) LOOP
        v_client_index := 1 + floor(random() * value)::integer;
        v_restaurant_index := (v_i - 1) % value + 1;
        v_item_count := 1 + floor(random() * 5)::integer;
        v_offset := floor(random() * 5)::integer;
        v_item_ids := ARRAY[]::uuid[];
        v_item_prices := ARRAY[]::numeric[];
        v_quantities := ARRAY[]::numeric[];
        v_order_amount := 0;

        -- Случайный старт и последовательные индексы по кругу дают
        -- 1..5 разных блюд одного ресторана без сканирования таблиц.
        FOR v_j IN 1..v_item_count LOOP
            v_product_index := (v_restaurant_index - 1) * 5
                               + (v_offset + v_j - 1) % 5 + 1;
            v_item_ids := array_append(v_item_ids, v_products[v_product_index]);
            v_item_prices := array_append(v_item_prices, v_prices[v_product_index]);
            v_quantities := array_append(v_quantities,
                (1 + floor(random() * 6)::integer)::numeric / 2);
            v_order_amount := v_order_amount + v_item_prices[v_j] * v_quantities[v_j];
        END LOOP;
        v_order_amount := round(v_order_amount, 2);

        v_order_status := v_order_statuses[
            1 + floor(random() * cardinality(v_order_statuses))::integer
        ];
        -- У каждого нового ресторана будет хотя бы один доставленный заказ.
        IF v_i <= value THEN
            v_order_status := v_order_statuses[
                array_position(v_order_statuses, 'доставлен'::lisanov_food.order_status)
            ];
        END IF;
        v_order_time := v_start + random() * (v_now - v_start);
        v_delivery_time := CASE WHEN v_order_status = 'доставлен'
            THEN v_order_time + random() * least(interval '3 hours', v_now - v_order_time)
            ELSE NULL END;

        INSERT INTO lisanov_food.order_data
            (courier_id, client_id, address_id, restaurant_id, order_timestamp,
             delivery_timestamp, order_amount, status, description)
        VALUES (
            v_couriers[1 + floor(random() * value)::integer],
            v_clients[v_client_index],
            v_addresses[value + (v_client_index - 1) * 4
                        + 1 + floor(random() * 4)::integer],
            v_restaurants[v_restaurant_index],
            v_order_time,
            v_delivery_time,
            v_order_amount,
            v_order_status,
            'Тестовый заказ ' || v_batch || '_' || v_i
        )
        RETURNING order_id INTO v_order_id;

        FOR v_j IN 1..v_item_count LOOP
            INSERT INTO lisanov_food.order_structure
                (order_id, product_id, quantity, unit_price)
            VALUES (v_order_id, v_item_ids[v_j], v_quantities[v_j], v_item_prices[v_j]);
        END LOOP;

        INSERT INTO lisanov_food.payment_data
            (order_id, payment_type, transaction_reference,
             transaction_timestamp, status)
        VALUES (
            v_order_id,
            v_payment_types[1 + floor(random() * cardinality(v_payment_types))::integer],
            'test_' || v_order_id::text,
            v_order_time + random() * least(interval '1 hour', v_now - v_order_time),
            v_payment_statuses[
                array_position(v_payment_statuses, 'успех'::lisanov_food.payment_status)
            ]
        );

        -- Первые три отзыва охватывают все типы; далее тип случайный.
        v_review_type := v_review_types[CASE
            WHEN v_i <= cardinality(v_review_types) THEN v_i
            ELSE 1 + floor(random() * cardinality(v_review_types))::integer END];
        v_entity_id := CASE v_review_type
            WHEN 'блюдо' THEN v_item_ids[1 + floor(random() * v_item_count)::integer]
            WHEN 'ресторан' THEN v_restaurants[v_restaurant_index]
            ELSE v_order_id END;
        v_review_start := coalesce(v_delivery_time, v_order_time);

        INSERT INTO lisanov_food.review_data
            (review_timestamp, entity_id, entity_type, order_id,
             description, photo_url, rating)
        VALUES (
            v_review_start + random() * (v_now - v_review_start),
            v_entity_id,
            v_review_type,
            v_order_id,
            'Тестовый отзыв ' || v_batch || '_' || v_i,
            CASE WHEN random() < 0.25 THEN NULL
                 ELSE 'https://example.invalid/review/' || v_order_id::text || '.jpg' END,
            1 + floor(random() * 5)::integer
        );
    END LOOP;

    -- BR-10.2, BR-10.7: воспроизводим месяцы в хронологическом порядке.
    -- Один агрегат по курьерам на месяц используется для выплаты и
    -- коэффициента следующего месяца. Старые партии не затрагиваются.
    FOR v_m IN 0..5 LOOP
        v_month := v_first_month + v_m * interval '1 month';
        WITH totals AS MATERIALIZED (
            SELECT c.courier_id, c.coefficient,
                   count(o.order_id) AS delivery_count,
                   coalesce(sum(round(o.order_amount * 0.10, 2)), 0) AS commission_sum
            FROM lisanov_food.courier AS c
            LEFT JOIN lisanov_food.order_data AS o
              ON o.courier_id = c.courier_id
             AND o.status = 'доставлен'
             AND o.order_timestamp >= v_month
             AND o.order_timestamp < v_month + interval '1 month'
            WHERE c.courier_id = ANY(v_couriers)
            GROUP BY c.courier_id, c.coefficient
        ), inserted AS (
            INSERT INTO lisanov_food.courier_pay
                (year, month, courier_id, amount, coefficient_used)
            SELECT extract(year FROM v_month)::integer,
                   extract(month FROM v_month)::integer,
                   t.courier_id,
                   round(t.coefficient * t.commission_sum, 2),
                   t.coefficient
            FROM totals AS t
            RETURNING courier_id
        )
        UPDATE lisanov_food.courier AS c
        SET coefficient = CASE
            WHEN t.delivery_count <= 150 THEN 0.10
            WHEN t.delivery_count <= 250 THEN 0.20
            WHEN t.delivery_count <= 500 THEN 0.30
            ELSE 0.50 END
        FROM totals AS t
        JOIN inserted AS p ON p.courier_id = t.courier_id
        WHERE c.courier_id = t.courier_id
          AND (c.status <> 'уволен'
               OR v_month < date_trunc('month', c.dismissal_date));
    END LOOP;
END;
$$;

-- FOOD-107: комиссии рассчитываются из исходной суммы с округлением каждого заказа.

CREATE OR REPLACE PROCEDURE lisanov_food.courier_salary()
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_month timestamp := date_trunc('month', localtimestamp);
    v_year integer := extract(year FROM v_month)::integer;
    v_month_number integer := extract(month FROM v_month)::integer;
    v_courier_ids uuid[];
BEGIN
    -- Два одновременных расчёта блокируют курьеров в одном порядке.
    -- Следующая команда при READ COMMITTED увидит результат предыдущего
    -- расчёта после ожидания блокировки. Новые курьеры, добавленные позже
    -- этого SELECT, будут обработаны следующим вызовом процедуры.
    SELECT array_agg(locked.courier_id)
    INTO v_courier_ids
    FROM (
        SELECT c.courier_id
        FROM lisanov_food.courier AS c
        ORDER BY c.courier_id
        FOR NO KEY UPDATE
    ) AS locked;

    IF v_courier_ids IS NULL THEN
        RETURN;
    END IF;

    WITH totals AS MATERIALIZED (
        SELECT c.courier_id,
               coalesce(cp.coefficient_used, c.coefficient) AS coefficient_used,
               count(o.order_id) AS delivery_count,
               coalesce(sum(round(o.order_amount * 0.10, 2)), 0::numeric) AS commission_sum
        FROM lisanov_food.courier AS c
        LEFT JOIN lisanov_food.courier_pay AS cp
          ON cp.courier_id = c.courier_id
         AND cp.year = v_year
         AND cp.month = v_month_number
        LEFT JOIN lisanov_food.order_data AS o
          ON o.courier_id = c.courier_id
         AND o.status = 'доставлен'
         -- Месяц заказа определяется по order_timestamp, как в тесте C.8.
         AND o.order_timestamp >= v_month
         AND o.order_timestamp < v_month + interval '1 month'
        WHERE c.courier_id = ANY(v_courier_ids)
        GROUP BY c.courier_id, c.coefficient, cp.coefficient_used
    ), paid AS (
        INSERT INTO lisanov_food.courier_pay
            (year, month, courier_id, amount, coefficient_used)
        SELECT v_year, v_month_number, t.courier_id,
               round(t.coefficient_used * t.commission_sum, 2),
               t.coefficient_used
        FROM totals AS t
        ORDER BY t.courier_id
        -- BR-10.3: повторный вызов обновляет выплату за тот же месяц.
        -- Применённый коэффициент сохраняется: он уже выбран в totals.
        ON CONFLICT (year, month, courier_id) DO UPDATE
        SET amount = EXCLUDED.amount
        RETURNING courier_id
    )
    UPDATE lisanov_food.courier AS c
    SET coefficient = CASE
        WHEN t.delivery_count <= 150 THEN 0.10
        WHEN t.delivery_count <= 250 THEN 0.20
        WHEN t.delivery_count <= 500 THEN 0.30
        ELSE 0.50 END
    FROM totals AS t
    JOIN paid AS p ON p.courier_id = t.courier_id
    WHERE c.courier_id = t.courier_id
      -- BR-10.6: уволенным выплата положена, но коэффициент не меняется.
      AND c.status <> 'уволен';
END;
$$;

-- Совместимый SQL-интерфейс: производные атрибуты вычисляются при чтении.
-- Базовые отношения order_data/payment_data/review_data не хранят их.
-- Порядок и типы колонок повторяют прежний интерфейс.
CREATE VIEW lisanov_food."order" AS
SELECT o.order_id,
       o.courier_id,
       o.client_id,
       o.address_id,
       o.restaurant_id,
       o.order_timestamp,
       o.delivery_timestamp,
       o.order_amount,
       round(o.order_amount * 0.10, 2)::numeric(14, 2) AS commission,
       (o.order_amount + round(o.order_amount * 0.10, 2))::numeric(14, 2) AS total_amount,
       o.status,
       CASE
           WHEN p.success_count > 0 THEN 'оплачен'
           WHEN p.attempt_count > 0 AND p.error_count = p.attempt_count THEN 'ошибка'
           ELSE 'ожидает'
       END::lisanov_food.order_pay_status AS pay_status,
       o.description
FROM lisanov_food.order_data AS o
CROSS JOIN LATERAL (
    SELECT count(*) AS attempt_count,
           count(*) FILTER (WHERE pd.status = 'успех') AS success_count,
           count(*) FILTER (WHERE pd.status = 'ошибка') AS error_count
    FROM lisanov_food.payment_data AS pd
    WHERE pd.order_id = o.order_id
) AS p;

CREATE VIEW lisanov_food.payment AS
SELECT p.payment_id,
       p.order_id,
       p.payment_type,
       (o.order_amount + round(o.order_amount * 0.10, 2))::numeric(14, 2) AS amount,
       p.transaction_reference,
       p.transaction_timestamp,
       p.status
FROM lisanov_food.payment_data AS p
JOIN lisanov_food.order_data AS o ON o.order_id = p.order_id;

CREATE VIEW lisanov_food.review AS
SELECT r.review_id,
       o.client_id,
       r.review_timestamp,
       r.entity_id,
       r.entity_type,
       r.order_id,
       r.description,
       r.photo_url,
       r.rating
FROM lisanov_food.review_data AS r
JOIN lisanov_food.order_data AS o ON o.order_id = r.order_id;

-- DEFAULT задаётся на представлении: пропущенное значение получает DEFAULT,
-- а явно переданный NULL в хранимой обязательной колонке отклоняется базой.
ALTER VIEW lisanov_food."order" ALTER COLUMN order_id SET DEFAULT exts.uuid_generate_v4();
ALTER VIEW lisanov_food."order" ALTER COLUMN order_timestamp SET DEFAULT localtimestamp;
ALTER VIEW lisanov_food."order" ALTER COLUMN pay_status SET DEFAULT 'ожидает'::lisanov_food.order_pay_status;
ALTER VIEW lisanov_food.payment ALTER COLUMN payment_id SET DEFAULT exts.uuid_generate_v4();
ALTER VIEW lisanov_food.payment ALTER COLUMN transaction_timestamp SET DEFAULT localtimestamp;
ALTER VIEW lisanov_food.review ALTER COLUMN review_id SET DEFAULT exts.uuid_generate_v4();
ALTER VIEW lisanov_food.review ALTER COLUMN review_timestamp SET DEFAULT localtimestamp;

-- Входной NULL производного атрибута означает «вычислить». Триггер строки
-- не отличает пропуск такой колонки от явного NULL. В результате чтения
-- атрибут остаётся обязательным и никогда не хранится отдельно.
-- При UPDATE NEW содержит также неизменённые значения OLD: их разрешаем,
-- даже когда меняется источник вычисления. Новое отличающееся ненулевое
-- значение принимается только при совпадении с результатом вычисления.
-- UPDATE/DELETE дополнительно сравнивают все хранимые атрибуты с OLD.
-- Это не даёт старому снимку представления затереть конкурентную запись;
-- при конфликте SQLSTATE 40001 требует повторить всю транзакцию.

CREATE FUNCTION lisanov_food.write_order_view()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_result record;
BEGIN
    IF TG_OP = 'DELETE' THEN
        DELETE FROM lisanov_food.order_data
        WHERE order_id = OLD.order_id
          AND ROW(courier_id, client_id, address_id, restaurant_id,
                  order_timestamp, delivery_timestamp, order_amount, status, description)
              IS NOT DISTINCT FROM
              ROW(OLD.courier_id, OLD.client_id, OLD.address_id, OLD.restaurant_id,
                  OLD.order_timestamp, OLD.delivery_timestamp, OLD.order_amount, OLD.status, OLD.description);
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Заказ изменён или удалён другой операцией; повторите транзакцию'
                USING ERRCODE = '40001';
        END IF;
        RETURN OLD;
    END IF;

    IF TG_OP = 'INSERT' THEN
        INSERT INTO lisanov_food.order_data
            (order_id, courier_id, client_id, address_id, restaurant_id,
             order_timestamp, delivery_timestamp, order_amount, status, description)
        VALUES
            (NEW.order_id, NEW.courier_id, NEW.client_id, NEW.address_id,
             NEW.restaurant_id, NEW.order_timestamp, NEW.delivery_timestamp,
             NEW.order_amount, NEW.status, NEW.description);
    ELSE
        UPDATE lisanov_food.order_data
        SET order_id = NEW.order_id,
            courier_id = NEW.courier_id,
            client_id = NEW.client_id,
            address_id = NEW.address_id,
            restaurant_id = NEW.restaurant_id,
            order_timestamp = NEW.order_timestamp,
            delivery_timestamp = NEW.delivery_timestamp,
            order_amount = NEW.order_amount,
            status = NEW.status,
            description = NEW.description
        WHERE order_id = OLD.order_id
          AND ROW(courier_id, client_id, address_id, restaurant_id,
                  order_timestamp, delivery_timestamp, order_amount, status, description)
              IS NOT DISTINCT FROM
              ROW(OLD.courier_id, OLD.client_id, OLD.address_id, OLD.restaurant_id,
                  OLD.order_timestamp, OLD.delivery_timestamp, OLD.order_amount, OLD.status, OLD.description);
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Заказ изменён или удалён другой операцией; повторите транзакцию'
                USING ERRCODE = '40001';
        END IF;
    END IF;

    SELECT o.* INTO STRICT v_result
    FROM lisanov_food."order" AS o
    WHERE o.order_id = NEW.order_id;

    IF TG_OP = 'INSERT' THEN
        IF NEW.commission IS NOT NULL AND NEW.commission IS DISTINCT FROM v_result.commission THEN
            RAISE EXCEPTION 'BR-7.10: комиссия заказа вычисляется как 10%% суммы блюд; ожидается %', v_result.commission
                USING ERRCODE = '23514';
        END IF;
        IF NEW.total_amount IS NOT NULL AND NEW.total_amount IS DISTINCT FROM v_result.total_amount THEN
            RAISE EXCEPTION 'BR-7.10: итог заказа вычисляется из суммы блюд и комиссии; ожидается %', v_result.total_amount
                USING ERRCODE = '23514';
        END IF;
        IF NEW.pay_status IS NOT NULL AND NEW.pay_status IS DISTINCT FROM v_result.pay_status THEN
            RAISE EXCEPTION 'BR-8.7: статус оплаты определяется попытками оплаты; ожидается %', v_result.pay_status
                USING ERRCODE = '23514';
        END IF;
    ELSE
        IF NEW.commission IS NOT NULL
           AND NEW.commission IS DISTINCT FROM OLD.commission
           AND NEW.commission IS DISTINCT FROM v_result.commission THEN
            RAISE EXCEPTION 'BR-7.10: комиссия заказа вычисляется как 10%% суммы блюд; ожидается %', v_result.commission
                USING ERRCODE = '23514';
        END IF;
        IF NEW.total_amount IS NOT NULL
           AND NEW.total_amount IS DISTINCT FROM OLD.total_amount
           AND NEW.total_amount IS DISTINCT FROM v_result.total_amount THEN
            RAISE EXCEPTION 'BR-7.10: итог заказа вычисляется из суммы блюд и комиссии; ожидается %', v_result.total_amount
                USING ERRCODE = '23514';
        END IF;
        IF NEW.pay_status IS NOT NULL
           AND NEW.pay_status IS DISTINCT FROM OLD.pay_status
           AND NEW.pay_status IS DISTINCT FROM v_result.pay_status THEN
            RAISE EXCEPTION 'BR-8.7: статус оплаты определяется попытками оплаты; ожидается %', v_result.pay_status
                USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN v_result;
END;
$$;

CREATE TRIGGER order_view_write
INSTEAD OF INSERT OR UPDATE OR DELETE ON lisanov_food."order"
FOR EACH ROW EXECUTE FUNCTION lisanov_food.write_order_view();

CREATE FUNCTION lisanov_food.write_payment_view()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_result record;
BEGIN
    IF TG_OP = 'DELETE' THEN
        DELETE FROM lisanov_food.payment_data
        WHERE payment_id = OLD.payment_id
          AND ROW(order_id, payment_type, transaction_reference, transaction_timestamp, status)
              IS NOT DISTINCT FROM
              ROW(OLD.order_id, OLD.payment_type, OLD.transaction_reference, OLD.transaction_timestamp, OLD.status);
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Оплата изменена или удалена другой операцией; повторите транзакцию'
                USING ERRCODE = '40001';
        END IF;
        RETURN OLD;
    END IF;

    -- Сначала базовый BEFORE-триггер блокирует связанные заказы.
    -- Проверка суммы после записи использует актуальный итог под блокировкой;
    -- её ошибка откатывает и запись, и все побочные эффекты триггеров.
    IF TG_OP = 'INSERT' THEN
        INSERT INTO lisanov_food.payment_data
            (payment_id, order_id, payment_type, transaction_reference,
             transaction_timestamp, status)
        VALUES
            (NEW.payment_id, NEW.order_id, NEW.payment_type,
             NEW.transaction_reference, NEW.transaction_timestamp, NEW.status);
    ELSE
        UPDATE lisanov_food.payment_data
        SET payment_id = NEW.payment_id,
            order_id = NEW.order_id,
            payment_type = NEW.payment_type,
            transaction_reference = NEW.transaction_reference,
            transaction_timestamp = NEW.transaction_timestamp,
            status = NEW.status
        WHERE payment_id = OLD.payment_id
          AND ROW(order_id, payment_type, transaction_reference, transaction_timestamp, status)
              IS NOT DISTINCT FROM
              ROW(OLD.order_id, OLD.payment_type, OLD.transaction_reference, OLD.transaction_timestamp, OLD.status);
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Оплата изменена или удалена другой операцией; повторите транзакцию'
                USING ERRCODE = '40001';
        END IF;
    END IF;

    SELECT p.* INTO STRICT v_result
    FROM lisanov_food.payment AS p
    WHERE p.payment_id = NEW.payment_id;

    IF TG_OP = 'INSERT' THEN
        IF NEW.amount IS NOT NULL AND NEW.amount IS DISTINCT FROM v_result.amount THEN
            RAISE EXCEPTION 'BR-8.4: сумма оплаты должна совпадать с итогом заказа: %', v_result.amount
                USING ERRCODE = '23514';
        END IF;
    ELSE
        IF NEW.amount IS NOT NULL
           AND NEW.amount IS DISTINCT FROM OLD.amount
           AND NEW.amount IS DISTINCT FROM v_result.amount THEN
            RAISE EXCEPTION 'BR-8.4: сумма оплаты должна совпадать с итогом заказа: %', v_result.amount
                USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN v_result;
END;
$$;

CREATE TRIGGER payment_view_write
INSTEAD OF INSERT OR UPDATE OR DELETE ON lisanov_food.payment
FOR EACH ROW EXECUTE FUNCTION lisanov_food.write_payment_view();

CREATE FUNCTION lisanov_food.write_review_view()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_result record;
BEGIN
    IF TG_OP = 'DELETE' THEN
        DELETE FROM lisanov_food.review_data
        WHERE review_id = OLD.review_id
          AND ROW(review_timestamp, entity_id, entity_type, order_id, description, photo_url, rating)
              IS NOT DISTINCT FROM
              ROW(OLD.review_timestamp, OLD.entity_id, OLD.entity_type, OLD.order_id,
                  OLD.description, OLD.photo_url, OLD.rating);
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Отзыв изменён или удалён другой операцией; повторите транзакцию'
                USING ERRCODE = '40001';
        END IF;
        RETURN OLD;
    END IF;

    IF TG_OP = 'INSERT' THEN
        INSERT INTO lisanov_food.review_data
            (review_id, review_timestamp, entity_id, entity_type, order_id,
             description, photo_url, rating)
        VALUES
            (NEW.review_id, NEW.review_timestamp, NEW.entity_id, NEW.entity_type,
             NEW.order_id, NEW.description, NEW.photo_url, NEW.rating);
    ELSE
        UPDATE lisanov_food.review_data
        SET review_id = NEW.review_id,
            review_timestamp = NEW.review_timestamp,
            entity_id = NEW.entity_id,
            entity_type = NEW.entity_type,
            order_id = NEW.order_id,
            description = NEW.description,
            photo_url = NEW.photo_url,
            rating = NEW.rating
        WHERE review_id = OLD.review_id
          AND ROW(review_timestamp, entity_id, entity_type, order_id, description, photo_url, rating)
              IS NOT DISTINCT FROM
              ROW(OLD.review_timestamp, OLD.entity_id, OLD.entity_type, OLD.order_id,
                  OLD.description, OLD.photo_url, OLD.rating);
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Отзыв изменён или удалён другой операцией; повторите транзакцию'
                USING ERRCODE = '40001';
        END IF;
    END IF;

    SELECT r.* INTO STRICT v_result
    FROM lisanov_food.review AS r
    WHERE r.review_id = NEW.review_id;

    IF TG_OP = 'INSERT' THEN
        IF NEW.client_id IS NOT NULL AND NEW.client_id IS DISTINCT FROM v_result.client_id THEN
            RAISE EXCEPTION 'BR-9.2: автором отзыва должен быть клиент заказа: %', v_result.client_id
                USING ERRCODE = '23514';
        END IF;
    ELSE
        IF NEW.client_id IS NOT NULL
           AND NEW.client_id IS DISTINCT FROM OLD.client_id
           AND NEW.client_id IS DISTINCT FROM v_result.client_id THEN
            RAISE EXCEPTION 'BR-9.2: автором отзыва должен быть клиент заказа: %', v_result.client_id
                USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN v_result;
END;
$$;

CREATE TRIGGER review_view_write
INSTEAD OF INSERT OR UPDATE OR DELETE ON lisanov_food.review
FOR EACH ROW EXECUTE FUNCTION lisanov_food.write_review_view();

-- *_details — явно названные представления для чтения. OFFSET 0 не меняет
-- строки, но исключает автоматическое преобразование DML в запись через
-- вложенное представление и тем самым оставляет один интерфейс изменения.
CREATE VIEW lisanov_food.order_details AS SELECT * FROM lisanov_food."order" OFFSET 0;
CREATE VIEW lisanov_food.payment_details AS SELECT * FROM lisanov_food.payment OFFSET 0;
CREATE VIEW lisanov_food.review_details AS SELECT * FROM lisanov_food.review OFFSET 0;

COMMENT ON VIEW lisanov_food."order" IS
    'Совместимый интерфейс заказов. commission, total_amount и pay_status вычисляются; INSERT/UPDATE/DELETE изменяют order_data. TRUNCATE выполняется только для базовых таблиц или через erase_test_data().';
COMMENT ON VIEW lisanov_food.payment IS
    'Совместимый интерфейс попыток оплаты. amount вычисляется из текущего заказа; INSERT/UPDATE/DELETE изменяют payment_data.';
COMMENT ON VIEW lisanov_food.review IS
    'Совместимый интерфейс отзывов. client_id вычисляется из текущего заказа; INSERT/UPDATE/DELETE изменяют review_data и запускают пересчёт рейтингов.';
COMMENT ON VIEW lisanov_food.order_details IS
    'Заказы с вычисляемой комиссией, итогом и статусом оплаты; представление только для чтения.';
COMMENT ON VIEW lisanov_food.payment_details IS
    'Попытки оплаты с текущей суммой заказа; представление только для чтения.';
COMMENT ON VIEW lisanov_food.review_details IS
    'Отзывы с текущим клиентом связанного заказа; представление только для чтения.';

-- Отчёты считают производные суммы из нормализованного хранения.

CREATE OR REPLACE FUNCTION lisanov_food.get_statistic()
RETURNS TABLE (
    restaurant_name text,
    best_product_name text,
    total_amount numeric,
    avg_amount numeric,
    best_user text
)
LANGUAGE sql
VOLATILE -- При равных результатах победитель выбирается через random().
SET search_path = pg_catalog, lisanov_food
AS $$
    -- BR-11.8: таблицу заказов читаем один раз. Промежуточный набор
    -- используется для трёх разных расчётов: денег, блюд и клиентов.
    WITH delivered AS MATERIALIZED (
        SELECT o.order_id, o.restaurant_id, o.client_id,
               (o.order_amount + round(o.order_amount * 0.10, 2))::numeric(14,2) AS total_amount
        FROM lisanov_food.order_data AS o
        WHERE o.status = 'доставлен'
    ), order_totals AS (
        -- Считаем деньги до соединения с позициями: многопозиционный
        -- заказ должен войти в SUM и AVG только один раз.
        SELECT d.restaurant_id,
               sum(d.total_amount) AS total_amount,
               avg(d.total_amount) AS avg_amount
        FROM delivered AS d
        GROUP BY d.restaurant_id
    ), product_totals AS (
        SELECT d.restaurant_id, os.product_id,
               sum(os.quantity) AS quantity
        FROM delivered AS d
        JOIN lisanov_food.order_structure AS os ON os.order_id = d.order_id
        GROUP BY d.restaurant_id, os.product_id
    ), best_products AS (
        -- DISTINCT ON оставляет одного победителя на ресторан.
        -- random() разрешает ничью только при одинаковой сумме количества.
        SELECT DISTINCT ON (pt.restaurant_id)
               pt.restaurant_id, pt.product_id
        FROM product_totals AS pt
        ORDER BY pt.restaurant_id, pt.quantity DESC, random()
    ), client_totals AS (
        SELECT d.restaurant_id, d.client_id, count(*) AS order_count
        FROM delivered AS d
        GROUP BY d.restaurant_id, d.client_id
    ), best_clients AS (
        SELECT DISTINCT ON (ct.restaurant_id)
               ct.restaurant_id, ct.client_id
        FROM client_totals AS ct
        ORDER BY ct.restaurant_id, ct.order_count DESC, random()
    )
    SELECT r.restaurant_name::text,
           p.product_name::text,
           coalesce(ot.total_amount, 0::numeric),
           ot.avg_amount,
           c.login::text -- BR-2.6: у клиента хранится логин, а не ФИО.
    FROM lisanov_food.restaurant AS r
    LEFT JOIN order_totals AS ot ON ot.restaurant_id = r.restaurant_id
    LEFT JOIN best_products AS bp ON bp.restaurant_id = r.restaurant_id
    LEFT JOIN lisanov_food.product AS p ON p.product_id = bp.product_id
    LEFT JOIN best_clients AS bc ON bc.restaurant_id = r.restaurant_id
    LEFT JOIN lisanov_food.client AS c ON c.client_id = bc.client_id;
$$;

CREATE VIEW lisanov_food.how_much_money AS
WITH RECURSIVE order_totals AS MATERIALIZED (
    SELECT date_trunc('month', o.order_timestamp)::date AS month_start,
           sum(o.order_amount) AS sum_no_commission,
           sum((o.order_amount + round(o.order_amount * 0.10, 2))::numeric(14,2)) AS sum_with_commission
    FROM lisanov_food.order_data AS o
    WHERE o.status = 'доставлен'
    GROUP BY date_trunc('month', o.order_timestamp)::date
), months (month_start, last_month) AS (
    -- Первый месяц и граница берутся только из доставленных заказов.
    SELECT min(ot.month_start), max(ot.month_start)
    FROM order_totals AS ot
    HAVING min(ot.month_start) IS NOT NULL

    UNION ALL

    SELECT (m.month_start + interval '1 month')::date, m.last_month
    FROM months AS m
    WHERE m.month_start < m.last_month
), pay_totals AS (
    -- Независимый итог выплат исключает размножение сумм при JOIN.
    SELECT cp.year, cp.month, sum(cp.amount) AS amount
    FROM lisanov_food.courier_pay AS cp
    GROUP BY cp.year, cp.month
), monthly AS (
    SELECT m.month_start,
           coalesce(ot.sum_no_commission, 0::numeric) AS sum_no_commission,
           coalesce(ot.sum_with_commission, 0::numeric) AS sum_with_commission,
           coalesce(ot.sum_with_commission, 0::numeric)
               - coalesce(ot.sum_no_commission, 0::numeric) AS commission,
           coalesce(pt.amount, 0::numeric) AS courier_pay
    FROM months AS m
    LEFT JOIN order_totals AS ot ON ot.month_start = m.month_start
    LEFT JOIN pay_totals AS pt
      ON pt.year = extract(year FROM m.month_start)
     AND pt.month = extract(month FROM m.month_start)
), compared AS (
    -- LAG применяется после заполнения пропусков: это предыдущий
    -- календарный месяц, даже если в нём не было заказов.
    SELECT m.month_start, m.sum_no_commission, m.sum_with_commission,
           m.commission, m.courier_pay,
           lag(m.commission) OVER (ORDER BY m.month_start) AS prev_commission
    FROM monthly AS m
)
SELECT to_char(c.month_start, 'YYYY-MM') AS year_month,
       c.sum_no_commission,
       c.sum_with_commission,
       c.commission,
       c.prev_commission,
       c.commission - c.prev_commission AS commission_diff,
       c.courier_pay,
       c.commission - c.courier_pay AS net_profit
FROM compared AS c;

-- Если в месяце без заказов есть историческая выплата, она сохраняется,
-- а net_profit отрицателен. Выплаты вне диапазона заказов не добавляют
-- месяцы к отчёту: диапазон прямо определён в FOOD-108.

COMMIT;
