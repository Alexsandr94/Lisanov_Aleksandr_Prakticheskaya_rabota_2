-- FOOD-101–108: итоговая схема для пустой базы; exts.uuid-ossp должен быть установлен.

BEGIN;
SET LOCAL standard_conforming_strings = on;
SET LOCAL check_function_bodies = false;
SET LOCAL search_path = pg_catalog;

CREATE SCHEMA lisanov_food;

CREATE TYPE lisanov_food.courier_status AS ENUM (
    'свободен',
    'занят',
    'на_доставке',
    'уволен'
);

CREATE TYPE lisanov_food.order_pay_status AS ENUM (
    'ожидает',
    'оплачен',
    'ошибка'
);

CREATE TYPE lisanov_food.order_status AS ENUM (
    'создан',
    'готовится',
    'в_доставке',
    'доставлен',
    'отменён'
);

CREATE TYPE lisanov_food.payment_status AS ENUM (
    'успех',
    'ошибка',
    'в_обработке'
);

CREATE TYPE lisanov_food.payment_type AS ENUM (
    'карта',
    'наличные',
    'безнал'
);

CREATE TYPE lisanov_food.product_status AS ENUM (
    'доступно',
    'нет_в_наличии',
    'архив'
);

CREATE TYPE lisanov_food.restaurant_status AS ENUM (
    'активен',
    'неактивен'
);

CREATE TYPE lisanov_food.review_entity_type AS ENUM (
    'блюдо',
    'ресторан',
    'заказ'
);

CREATE PROCEDURE lisanov_food.add_product(IN p_restaurant_id uuid, IN p_product_category_id uuid, IN p_name text, IN p_price numeric, IN p_rating numeric, IN p_status lisanov_food.product_status, IN p_description text, IN p_photo_url text DEFAULT NULL::text)
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
    AS $$
BEGIN
    IF p_restaurant_id IS NULL THEN
        RAISE EXCEPTION 'BR-5.1: restaurant_id обязателен'
            USING ERRCODE = '23502';
    END IF;
    IF p_product_category_id IS NULL THEN
        RAISE EXCEPTION 'BR-5.1: product_category_id обязателен'
            USING ERRCODE = '23502';
    END IF;

    IF p_name IS NULL THEN
        RAISE EXCEPTION 'BR-5.2: название блюда обязательно'
            USING ERRCODE = '23502';
    END IF;
    IF btrim(p_name) = '' THEN
        RAISE EXCEPTION 'BR-5.2: название блюда не может быть пустым'
            USING ERRCODE = '23514';
    END IF;
    IF char_length(p_name) > 200 THEN
        RAISE EXCEPTION 'Название блюда не должно превышать 200 символов'
            USING ERRCODE = '22001';
    END IF;

    IF p_price IS NULL THEN
        RAISE EXCEPTION 'BR-5.3: цена блюда обязательна'
            USING ERRCODE = '23502';
    END IF;

    IF p_price < 0
       OR p_price IN ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric) THEN
        RAISE EXCEPTION 'BR-5.3: цена блюда должна быть конечным неотрицательным числом'
            USING ERRCODE = '23514';
    END IF;
    IF round(p_price, 2) > 9999999999.99 THEN
        RAISE EXCEPTION 'Цена после округления не должна превышать 9999999999.99'
            USING ERRCODE = '22003';
    END IF;

    IF p_rating IS NOT NULL THEN
        RAISE EXCEPTION 'BR-9.7: у нового блюда ещё нет отзывов; передайте p_rating => NULL'
            USING ERRCODE = '23514';
    END IF;
    IF p_status IS NULL THEN
        RAISE EXCEPTION 'BR-5.5: статус блюда обязателен'
            USING ERRCODE = '23502';
    END IF;
    IF p_description IS NULL THEN
        RAISE EXCEPTION 'BR-5.2: описание блюда обязательно'
            USING ERRCODE = '23502';
    END IF;
    IF btrim(p_description) = '' THEN
        RAISE EXCEPTION 'BR-5.2: описание блюда не может быть пустым'
            USING ERRCODE = '23514';
    END IF;
    IF p_photo_url IS NOT NULL AND btrim(p_photo_url) = '' THEN
        RAISE EXCEPTION 'BR-5.6: укажите ссылку на фотографию или NULL'
            USING ERRCODE = '23514';
    END IF;

    PERFORM 1
    FROM lisanov_food.restaurant
    WHERE restaurant_id = p_restaurant_id
    FOR KEY SHARE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'BR-5.1: ресторан с ID % не существует', p_restaurant_id
            USING ERRCODE = '23503';
    END IF;

    PERFORM 1
    FROM lisanov_food.product_category
    WHERE product_category_id = p_product_category_id
    FOR KEY SHARE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'BR-5.1: категория с ID % не существует', p_product_category_id
            USING ERRCODE = '23503';
    END IF;

    INSERT INTO lisanov_food.product
        (product_name, product_category_id, price, restaurant_id,
         photo_url, rating, status, description)
    VALUES
        (p_name, p_product_category_id, p_price, p_restaurant_id,
         p_photo_url, p_rating, p_status, p_description);

END;
$$;

CREATE FUNCTION lisanov_food.check_order_consistency() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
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

    IF TG_OP = 'TRUNCATE' THEN
        IF EXISTS (SELECT 1 FROM lisanov_food.order_data) THEN
            RAISE EXCEPTION 'BR-7.14: нельзя очистить состав, оставив заказы без позиций'
                USING ERRCODE = '23514';
        END IF;
        RETURN NULL;
    END IF;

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

        SELECT o.restaurant_id, o.order_amount
        INTO v_restaurant_id, v_order_amount
        FROM lisanov_food.order_data AS o
        WHERE o.order_id = v_order_id;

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

        IF v_order_amount IS DISTINCT FROM v_items_amount THEN
            RAISE EXCEPTION 'BR-7.10: сумма заказа % равна %, а стоимость позиций равна %',
                v_order_id, v_order_amount, v_items_amount
                USING ERRCODE = '23514';
        END IF;
    END LOOP;

    RETURN NULL;
END;
$$;

CREATE FUNCTION lisanov_food.check_payment_consistency() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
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

CREATE FUNCTION lisanov_food.check_product_restaurant() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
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

CREATE FUNCTION lisanov_food.check_review_consistency() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
    AS $$
DECLARE
    v_order_ids uuid[] := ARRAY[]::uuid[];
    v_review_ids uuid[] := ARRAY[]::uuid[];
    v_order_id uuid;
    v_review_id uuid;
BEGIN
    IF TG_TABLE_NAME = 'order_structure' AND TG_OP = 'UPDATE' THEN
        IF OLD.order_id IS NOT DISTINCT FROM NEW.order_id
           AND OLD.product_id IS NOT DISTINCT FROM NEW.product_id THEN
            RETURN NULL;
        END IF;
    END IF;

    IF TG_TABLE_NAME = 'review_data' THEN
        IF TG_OP <> 'INSERT' THEN v_review_ids := array_append(v_review_ids, OLD.review_id); END IF;
        IF TG_OP <> 'DELETE' THEN v_review_ids := array_append(v_review_ids, NEW.review_id); END IF;
        SELECT array_agg(DISTINCT c.order_id) INTO v_order_ids
        FROM lisanov_food.review_context AS c WHERE c.review_id = ANY(v_review_ids);
    ELSE
        IF TG_OP <> 'INSERT' THEN v_order_ids := array_append(v_order_ids, OLD.order_id); END IF;
        IF TG_OP <> 'DELETE' THEN v_order_ids := array_append(v_order_ids, NEW.order_id); END IF;
    END IF;

    FOR v_order_id IN
        SELECT DISTINCT x.id FROM unnest(v_order_ids) AS x(id) ORDER BY x.id
    LOOP
        SELECT d.review_id INTO v_review_id
        FROM lisanov_food.review_data AS d
        JOIN lisanov_food.review_context AS c USING (review_id)
        JOIN lisanov_food.order_data AS o ON o.order_id = c.order_id
        WHERE c.order_id = v_order_id
          AND (d.client_id <> o.client_id
               OR (c.entity_type = 'заказ' AND c.entity_id <> o.order_id)
               OR (c.entity_type = 'ресторан' AND c.entity_id <> o.restaurant_id)
               OR (c.entity_type = 'блюдо' AND NOT EXISTS (
                   SELECT 1 FROM lisanov_food.order_structure AS os
                   WHERE os.order_id = c.order_id AND os.product_id = c.entity_id
               )))
        ORDER BY d.review_id LIMIT 1;
        IF FOUND THEN
            RAISE EXCEPTION 'BR-9.2: отзыв % должен принадлежать клиенту заказа % и оценивать объект этого заказа',
                v_review_id, v_order_id USING ERRCODE = '23514';
        END IF;
    END LOOP;
    RETURN NULL;
END;
$$;

CREATE PROCEDURE lisanov_food.courier_salary()
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
    AS $$
DECLARE
    v_month timestamp := date_trunc('month', localtimestamp);
    v_year integer := extract(year FROM v_month)::integer;
    v_month_number integer := extract(month FROM v_month)::integer;
    v_courier_ids uuid[];
BEGIN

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

      AND c.status <> 'уволен';
END;
$$;

CREATE PROCEDURE lisanov_food.erase_test_data()
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
    AS $$
BEGIN

    TRUNCATE TABLE
        lisanov_food.review_context,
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

CREATE FUNCTION lisanov_food.get_statistic() RETURNS TABLE(restaurant_name text, best_product_name text, total_amount numeric, avg_amount numeric, best_user text)
    LANGUAGE sql
    SET search_path TO 'pg_catalog', 'lisanov_food'
    AS $$

    WITH delivered AS MATERIALIZED (
        SELECT o.order_id, o.restaurant_id, o.client_id,
               (o.order_amount + round(o.order_amount * 0.10, 2))::numeric(14,2) AS total_amount
        FROM lisanov_food.order_data AS o
        WHERE o.status = 'доставлен'
    ), order_totals AS (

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
           c.login::text
    FROM lisanov_food.restaurant AS r
    LEFT JOIN order_totals AS ot ON ot.restaurant_id = r.restaurant_id
    LEFT JOIN best_products AS bp ON bp.restaurant_id = r.restaurant_id
    LEFT JOIN lisanov_food.product AS p ON p.product_id = bp.product_id
    LEFT JOIN best_clients AS bc ON bc.restaurant_id = r.restaurant_id
    LEFT JOIN lisanov_food.client AS c ON c.client_id = bc.client_id;
$$;

CREATE PROCEDURE lisanov_food.insert_test_data(IN value integer)
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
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

    IF value IS NULL OR value <= 0 THEN
        RAISE EXCEPTION 'insert_test_data: value должен быть положительным целым числом'
            USING ERRCODE = '22023';
    END IF;
    IF value > 2147483647 / 5 THEN
        RAISE EXCEPTION 'insert_test_data: value слишком велик для расчёта 5 * value'
            USING ERRCODE = '22023';
    END IF;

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

    FOR v_i IN 1..(5 * value) LOOP
        v_restaurant_index := (v_i - 1) / 5 + 1;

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

        v_review_type := v_review_types[CASE
            WHEN v_i <= cardinality(v_review_types) THEN v_i
            ELSE 1 + floor(random() * cardinality(v_review_types))::integer END];
        v_entity_id := CASE v_review_type
            WHEN 'блюдо' THEN v_item_ids[1 + floor(random() * v_item_count)::integer]
            WHEN 'ресторан' THEN v_restaurants[v_restaurant_index]
            ELSE v_order_id END;
        v_review_start := coalesce(v_delivery_time, v_order_time);

        WITH new_review AS (
            INSERT INTO lisanov_food.review_data
                (client_id, review_timestamp, description, photo_url, rating)
            VALUES (
                v_clients[v_client_index],
                v_review_start + random() * (v_now - v_review_start),
                'Тестовый отзыв ' || v_batch || '_' || v_i,
                CASE WHEN random() < 0.25 THEN NULL
                     ELSE 'https://example.invalid/review/' || v_order_id::text || '.jpg' END,
                1 + floor(random() * 5)::integer
            )
            RETURNING review_id
        )
        INSERT INTO lisanov_food.review_context
            (review_id, order_id, entity_type, entity_id)
        SELECT review_id, v_order_id, v_review_type, v_entity_id FROM new_review;
    END LOOP;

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

CREATE FUNCTION lisanov_food.lock_review_targets(p_order_ids uuid[], p_entity_types lisanov_food.review_entity_type[], p_entity_ids uuid[]) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
    AS $$
DECLARE
    v_target record;
    v_order_id uuid;
BEGIN
    FOR v_target IN
        SELECT DISTINCT x.entity_type, x.entity_id
        FROM unnest(p_entity_types, p_entity_ids) AS x(entity_type, entity_id)
        WHERE x.entity_type IN ('блюдо', 'ресторан')
        ORDER BY x.entity_type, x.entity_id
    LOOP
        IF v_target.entity_type = 'блюдо' THEN
            UPDATE lisanov_food.product AS p SET rating = p.rating
            WHERE p.product_id = v_target.entity_id;
        ELSE
            UPDATE lisanov_food.restaurant AS r SET rating = r.rating
            WHERE r.restaurant_id = v_target.entity_id;
        END IF;

    END LOOP;
    FOR v_order_id IN
        SELECT DISTINCT x.id FROM unnest(p_order_ids) AS x(id) ORDER BY x.id
    LOOP
        UPDATE lisanov_food.order_data AS o SET order_amount = o.order_amount
        WHERE o.order_id = v_order_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'BR-9.2: заказ % не найден в текущем снимке транзакции', v_order_id
                USING ERRCODE = '23503';
        END IF;
    END LOOP;
END;
$$;

CREATE FUNCTION lisanov_food.prepare_order_structure_change() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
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

CREATE FUNCTION lisanov_food.prepare_payment_change() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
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

CREATE FUNCTION lisanov_food.prepare_review_context_change() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
    AS $$
DECLARE
    v_order_ids uuid[] := ARRAY[]::uuid[];
    v_types lisanov_food.review_entity_type[] := ARRAY[]::lisanov_food.review_entity_type[];
    v_entities uuid[] := ARRAY[]::uuid[];
BEGIN
    IF TG_OP <> 'INSERT' THEN
        v_order_ids := array_append(v_order_ids, OLD.order_id);
        v_types := array_append(v_types, OLD.entity_type);
        v_entities := array_append(v_entities, OLD.entity_id);
    END IF;
    IF TG_OP <> 'DELETE' THEN
        v_order_ids := array_append(v_order_ids, NEW.order_id);
        v_types := array_append(v_types, NEW.entity_type);
        v_entities := array_append(v_entities, NEW.entity_id);
    END IF;
    PERFORM lisanov_food.lock_review_targets(v_order_ids, v_types, v_entities);

    IF TG_OP <> 'DELETE' THEN
        IF (NEW.entity_type = 'блюдо' AND NOT EXISTS (
                SELECT 1 FROM lisanov_food.product WHERE product_id = NEW.entity_id
           )) OR (NEW.entity_type = 'ресторан' AND NOT EXISTS (
                SELECT 1 FROM lisanov_food.restaurant WHERE restaurant_id = NEW.entity_id
           )) THEN
            RAISE EXCEPTION 'BR-9.2: объект отзыва % (%) не найден', NEW.entity_id, NEW.entity_type
                USING ERRCODE = '23503';
        END IF;
    END IF;
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
END;
$$;

CREATE FUNCTION lisanov_food.prepare_review_data_change() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
    AS $$
DECLARE
    v_ids uuid[] := ARRAY[]::uuid[];
    v_order_ids uuid[];
    v_types lisanov_food.review_entity_type[];
    v_entities uuid[];
    v_before jsonb;
    v_after jsonb;
BEGIN
    IF TG_OP <> 'INSERT' THEN v_ids := array_append(v_ids, OLD.review_id); END IF;
    IF TG_OP <> 'DELETE' THEN v_ids := array_append(v_ids, NEW.review_id); END IF;

    SELECT array_agg(c.order_id ORDER BY c.review_id),
           array_agg(c.entity_type ORDER BY c.review_id),
           array_agg(c.entity_id ORDER BY c.review_id),
           coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.review_id), '[]'::jsonb)
    INTO v_order_ids, v_types, v_entities, v_before
    FROM lisanov_food.review_context AS c WHERE c.review_id = ANY(v_ids);

    PERFORM lisanov_food.lock_review_targets(v_order_ids, v_types, v_entities);

    SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.review_id), '[]'::jsonb)
    INTO v_after
    FROM lisanov_food.review_context AS c WHERE c.review_id = ANY(v_ids);
    IF v_before IS DISTINCT FROM v_after THEN
        RAISE EXCEPTION 'Контекст отзыва изменён другой операцией; повторите транзакцию'
            USING ERRCODE = '40001';
    END IF;

    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
END;
$$;

CREATE FUNCTION lisanov_food.rating_change() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
    AS $$
DECLARE
    v_ids uuid[] := ARRAY[]::uuid[];
    v_types lisanov_food.review_entity_type[] := ARRAY[]::lisanov_food.review_entity_type[];
    v_entities uuid[] := ARRAY[]::uuid[];
    v_target record;
    v_rating numeric;
BEGIN
    IF TG_OP = 'TRUNCATE' THEN
        UPDATE lisanov_food.product SET rating = NULL WHERE rating IS NOT NULL;
        UPDATE lisanov_food.restaurant SET rating = NULL WHERE rating IS NOT NULL;
        RETURN NULL;
    END IF;

    IF TG_TABLE_NAME = 'review_context' THEN
        IF TG_OP <> 'INSERT' THEN
            v_types := array_append(v_types, OLD.entity_type);
            v_entities := array_append(v_entities, OLD.entity_id);
        END IF;
        IF TG_OP <> 'DELETE' THEN
            v_types := array_append(v_types, NEW.entity_type);
            v_entities := array_append(v_entities, NEW.entity_id);
        END IF;
    ELSE
        IF TG_OP <> 'INSERT' THEN v_ids := array_append(v_ids, OLD.review_id); END IF;
        IF TG_OP <> 'DELETE' THEN v_ids := array_append(v_ids, NEW.review_id); END IF;
        SELECT array_agg(c.entity_type ORDER BY c.review_id), array_agg(c.entity_id ORDER BY c.review_id)
        INTO v_types, v_entities
        FROM lisanov_food.review_context AS c WHERE c.review_id = ANY(v_ids);
    END IF;

    FOR v_target IN
        SELECT DISTINCT x.entity_type, x.entity_id
        FROM unnest(v_types, v_entities) AS x(entity_type, entity_id)
        WHERE x.entity_type IN ('блюдо', 'ресторан')
        ORDER BY x.entity_type, x.entity_id
    LOOP
        SELECT round(avg(d.rating), 2) INTO v_rating
        FROM lisanov_food.review_data AS d
        JOIN lisanov_food.review_context AS c USING (review_id)
        WHERE c.entity_type = v_target.entity_type AND c.entity_id = v_target.entity_id;
        IF v_target.entity_type = 'блюдо' THEN
            UPDATE lisanov_food.product SET rating = v_rating
            WHERE product_id = v_target.entity_id AND rating IS DISTINCT FROM v_rating;
        ELSE
            UPDATE lisanov_food.restaurant SET rating = v_rating
            WHERE restaurant_id = v_target.entity_id AND rating IS DISTINCT FROM v_rating;
        END IF;
    END LOOP;
    RETURN NULL;
END;
$$;

CREATE FUNCTION lisanov_food.write_order_view() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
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

CREATE FUNCTION lisanov_food.write_payment_view() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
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

CREATE FUNCTION lisanov_food.write_review_view() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'lisanov_food'
    AS $$
DECLARE
    v_current record;
    v_result record;
    v_client_id uuid;
    v_expected_client_id uuid;
    v_count bigint;
BEGIN
    IF TG_OP <> 'INSERT' THEN

        PERFORM 1 FROM lisanov_food.review_data
        WHERE review_id = OLD.review_id FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Отзыв изменён или удалён другой операцией; повторите транзакцию'
                USING ERRCODE = '40001';
        END IF;
        PERFORM 1 FROM lisanov_food.review_context
        WHERE review_id = OLD.review_id FOR UPDATE;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Контекст отзыва изменён или удалён другой операцией; повторите транзакцию'
                USING ERRCODE = '40001';
        END IF;

        SELECT r.* INTO STRICT v_current
        FROM lisanov_food.review AS r WHERE r.review_id = OLD.review_id;
        IF ROW(v_current.review_id, v_current.client_id, v_current.review_timestamp,
               v_current.entity_id, v_current.entity_type, v_current.order_id,
               v_current.description, v_current.photo_url, v_current.rating)
           IS DISTINCT FROM
           ROW(OLD.review_id, OLD.client_id, OLD.review_timestamp,
               OLD.entity_id, OLD.entity_type, OLD.order_id,
               OLD.description, OLD.photo_url, OLD.rating) THEN
            RAISE EXCEPTION 'Отзыв изменён другой операцией; повторите транзакцию'
                USING ERRCODE = '40001';
        END IF;
    END IF;

    IF TG_OP = 'DELETE' THEN

        WITH removed_context AS (
            DELETE FROM lisanov_food.review_context
            WHERE review_id = OLD.review_id
            RETURNING review_id
        )
        DELETE FROM lisanov_food.review_data
        WHERE review_id IN (SELECT review_id FROM removed_context);
        GET DIAGNOSTICS v_count = ROW_COUNT;
        IF v_count <> 1 THEN
            RAISE EXCEPTION 'Отзыв изменён или удалён другой операцией; повторите транзакцию'
                USING ERRCODE = '40001';
        END IF;
        RETURN OLD;
    END IF;

    SELECT o.client_id INTO v_expected_client_id
    FROM lisanov_food.order_data AS o WHERE o.order_id = NEW.order_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'BR-9.2: заказ отзыва % не найден', NEW.order_id
            USING ERRCODE = '23503';
    END IF;

    v_client_id := NEW.client_id;
    IF v_client_id IS NULL THEN
        v_client_id := v_expected_client_id;
    ELSIF TG_OP = 'UPDATE' THEN
        IF NEW.order_id IS DISTINCT FROM OLD.order_id
           AND NEW.client_id IS NOT DISTINCT FROM OLD.client_id THEN
            v_client_id := v_expected_client_id;
        END IF;
    END IF;

    IF v_client_id IS DISTINCT FROM v_expected_client_id THEN
        RAISE EXCEPTION 'BR-9.2: автором отзыва должен быть клиент заказа: %', v_expected_client_id
            USING ERRCODE = '23514';
    END IF;

    IF TG_OP = 'INSERT' THEN
        WITH inserted_data AS (
            INSERT INTO lisanov_food.review_data
                (review_id, client_id, review_timestamp, description, photo_url, rating)
            VALUES
                (NEW.review_id, v_client_id, NEW.review_timestamp,
                 NEW.description, NEW.photo_url, NEW.rating)
            RETURNING review_id
        )
        INSERT INTO lisanov_food.review_context (review_id, order_id, entity_type, entity_id)
        SELECT d.review_id, NEW.order_id, NEW.entity_type, NEW.entity_id
        FROM inserted_data AS d;
    ELSE
        WITH updated_data AS (
            UPDATE lisanov_food.review_data
            SET review_id = NEW.review_id,
                client_id = v_client_id,
                review_timestamp = NEW.review_timestamp,
                description = NEW.description,
                photo_url = NEW.photo_url,
                rating = NEW.rating
            WHERE review_id = OLD.review_id
            RETURNING review_id
        )
        UPDATE lisanov_food.review_context
        SET review_id = (SELECT review_id FROM updated_data),
            order_id = NEW.order_id,
            entity_type = NEW.entity_type,
            entity_id = NEW.entity_id
        WHERE review_id = OLD.review_id;
    END IF;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 1 THEN
        RAISE EXCEPTION 'Отзыв изменён или удалён другой операцией; повторите транзакцию'
            USING ERRCODE = '40001';
    END IF;

    SELECT o.client_id INTO v_expected_client_id
    FROM lisanov_food.order_data AS o WHERE o.order_id = NEW.order_id;
    IF v_client_id IS DISTINCT FROM v_expected_client_id THEN
        RAISE EXCEPTION 'BR-9.2: автором отзыва должен быть клиент заказа: %', v_expected_client_id
            USING ERRCODE = '23514';
    END IF;

    SELECT r.* INTO STRICT v_result
    FROM lisanov_food.review AS r WHERE r.review_id = NEW.review_id;
    RETURN v_result;
END;
$$;

SET LOCAL default_tablespace = '';

SET LOCAL default_table_access_method = heap;

CREATE TABLE lisanov_food.address (
    address_id uuid DEFAULT exts.uuid_generate_v4() NOT NULL,
    street character varying(200) NOT NULL,
    house_number character varying(20) NOT NULL,
    apartment_office character varying(20),
    CONSTRAINT address_apartment_office_not_blank CHECK (((apartment_office IS NULL) OR (btrim((apartment_office)::text) <> ''::text))),
    CONSTRAINT address_house_number_not_blank CHECK ((btrim((house_number)::text) <> ''::text)),
    CONSTRAINT address_street_not_blank CHECK ((btrim((street)::text) <> ''::text))
);

CREATE TABLE lisanov_food.client (
    client_id uuid DEFAULT exts.uuid_generate_v4() NOT NULL,
    login character varying(100) NOT NULL,
    password character varying(32) NOT NULL,
    phone_number character varying(20) NOT NULL,
    CONSTRAINT client_login_not_blank CHECK ((btrim((login)::text) <> ''::text)),
    CONSTRAINT client_password_md5_check CHECK (((password)::text ~ '^[0-9A-Fa-f]{32}$'::text)),
    CONSTRAINT client_phone_number_not_blank CHECK ((btrim((phone_number)::text) <> ''::text))
);

CREATE TABLE lisanov_food.client_address (
    client_id uuid NOT NULL,
    address_id uuid NOT NULL
);

CREATE TABLE lisanov_food.courier (
    courier_id uuid DEFAULT exts.uuid_generate_v4() NOT NULL,
    fio character varying(200) NOT NULL,
    phone_number character varying(20) NOT NULL,
    status lisanov_food.courier_status NOT NULL,
    hire_date date NOT NULL,
    dismissal_date date,
    coefficient numeric(3,2) DEFAULT 0.10 NOT NULL,
    CONSTRAINT courier_coefficient_check CHECK (((coefficient >= 0.10) AND (coefficient <= 0.50))),
    CONSTRAINT courier_dismissal_required_check CHECK (((status <> 'уволен'::lisanov_food.courier_status) OR (dismissal_date IS NOT NULL))),
    CONSTRAINT courier_employment_dates_check CHECK (((dismissal_date IS NULL) OR (dismissal_date >= hire_date))),
    CONSTRAINT courier_fio_not_blank CHECK ((btrim((fio)::text) <> ''::text)),
    CONSTRAINT courier_phone_number_not_blank CHECK ((btrim((phone_number)::text) <> ''::text))
);

CREATE TABLE lisanov_food.courier_pay (
    year integer NOT NULL,
    month integer NOT NULL,
    courier_id uuid NOT NULL,
    amount numeric(14,2) NOT NULL,
    coefficient_used numeric(3,2) NOT NULL,
    CONSTRAINT courier_pay_amount_check CHECK (((amount >= (0)::numeric) AND (amount <> 'NaN'::numeric))),
    CONSTRAINT courier_pay_coefficient_check CHECK (((coefficient_used >= 0.10) AND (coefficient_used <= 0.50))),
    CONSTRAINT courier_pay_month_check CHECK (((month >= 1) AND (month <= 12))),
    CONSTRAINT courier_pay_year_check CHECK ((year > 0))
);

CREATE TABLE lisanov_food.order_data (
    order_id uuid DEFAULT exts.uuid_generate_v4() CONSTRAINT order_order_id_not_null NOT NULL,
    courier_id uuid CONSTRAINT order_courier_id_not_null NOT NULL,
    client_id uuid CONSTRAINT order_client_id_not_null NOT NULL,
    address_id uuid CONSTRAINT order_address_id_not_null NOT NULL,
    restaurant_id uuid CONSTRAINT order_restaurant_id_not_null NOT NULL,
    order_timestamp timestamp without time zone DEFAULT LOCALTIMESTAMP CONSTRAINT order_order_timestamp_not_null NOT NULL,
    delivery_timestamp timestamp without time zone,
    order_amount numeric(14,2) CONSTRAINT order_order_amount_not_null NOT NULL,
    status lisanov_food.order_status CONSTRAINT order_status_not_null NOT NULL,
    description text CONSTRAINT order_description_not_null NOT NULL,
    CONSTRAINT order_amount_check CHECK (((order_amount >= (0)::numeric) AND (order_amount <> 'NaN'::numeric))),
    CONSTRAINT order_delivery_required_check CHECK (((status <> 'доставлен'::lisanov_food.order_status) OR (delivery_timestamp IS NOT NULL))),
    CONSTRAINT order_delivery_time_check CHECK (((delivery_timestamp IS NULL) OR (delivery_timestamp >= order_timestamp))),
    CONSTRAINT order_description_not_blank CHECK ((btrim(description) <> ''::text)),
    CONSTRAINT order_timestamp_finite_check CHECK (isfinite(order_timestamp)),
    CONSTRAINT order_total_amount_check CHECK ((((order_amount + round((order_amount * 0.10), 2)))::numeric(14,2) >= (1000)::numeric))
);

CREATE VIEW lisanov_food.how_much_money AS
 WITH RECURSIVE order_totals AS MATERIALIZED (
         SELECT (date_trunc('month'::text, o.order_timestamp))::date AS month_start,
            sum(o.order_amount) AS sum_no_commission,
            sum(((o.order_amount + round((o.order_amount * 0.10), 2)))::numeric(14,2)) AS sum_with_commission
           FROM lisanov_food.order_data o
          WHERE (o.status = 'доставлен'::lisanov_food.order_status)
          GROUP BY ((date_trunc('month'::text, o.order_timestamp))::date)
        ), months(month_start, last_month) AS (
         SELECT min(ot.month_start) AS min,
            max(ot.month_start) AS max
           FROM order_totals ot
         HAVING (min(ot.month_start) IS NOT NULL)
        UNION ALL
         SELECT ((m.month_start + '1 mon'::interval))::date AS date,
            m.last_month
           FROM months m
          WHERE (m.month_start < m.last_month)
        ), pay_totals AS (
         SELECT cp.year,
            cp.month,
            sum(cp.amount) AS amount
           FROM lisanov_food.courier_pay cp
          GROUP BY cp.year, cp.month
        ), monthly AS (
         SELECT m.month_start,
            COALESCE(ot.sum_no_commission, (0)::numeric) AS sum_no_commission,
            COALESCE(ot.sum_with_commission, (0)::numeric) AS sum_with_commission,
            (COALESCE(ot.sum_with_commission, (0)::numeric) - COALESCE(ot.sum_no_commission, (0)::numeric)) AS commission,
            COALESCE(pt.amount, (0)::numeric) AS courier_pay
           FROM ((months m
             LEFT JOIN order_totals ot ON ((ot.month_start = m.month_start)))
             LEFT JOIN pay_totals pt ON ((((pt.year)::numeric = EXTRACT(year FROM m.month_start)) AND ((pt.month)::numeric = EXTRACT(month FROM m.month_start)))))
        ), compared AS (
         SELECT m.month_start,
            m.sum_no_commission,
            m.sum_with_commission,
            m.commission,
            m.courier_pay,
            lag(m.commission) OVER (ORDER BY m.month_start) AS prev_commission
           FROM monthly m
        )
 SELECT to_char((month_start)::timestamp with time zone, 'YYYY-MM'::text) AS year_month,
    sum_no_commission,
    sum_with_commission,
    commission,
    prev_commission,
    (commission - prev_commission) AS commission_diff,
    courier_pay,
    (commission - courier_pay) AS net_profit
   FROM compared c;

CREATE TABLE lisanov_food.payment_data (
    payment_id uuid DEFAULT exts.uuid_generate_v4() CONSTRAINT payment_payment_id_not_null NOT NULL,
    order_id uuid CONSTRAINT payment_order_id_not_null NOT NULL,
    payment_type lisanov_food.payment_type CONSTRAINT payment_payment_type_not_null NOT NULL,
    transaction_reference character varying(128) CONSTRAINT payment_transaction_reference_not_null NOT NULL,
    transaction_timestamp timestamp without time zone DEFAULT LOCALTIMESTAMP CONSTRAINT payment_transaction_timestamp_not_null NOT NULL,
    status lisanov_food.payment_status CONSTRAINT payment_status_not_null NOT NULL,
    CONSTRAINT payment_transaction_reference_not_blank CHECK ((btrim((transaction_reference)::text) <> ''::text))
);

CREATE VIEW lisanov_food."order" AS
 SELECT o.order_id,
    o.courier_id,
    o.client_id,
    o.address_id,
    o.restaurant_id,
    o.order_timestamp,
    o.delivery_timestamp,
    o.order_amount,
    (round((o.order_amount * 0.10), 2))::numeric(14,2) AS commission,
    ((o.order_amount + round((o.order_amount * 0.10), 2)))::numeric(14,2) AS total_amount,
    o.status,
    (
        CASE
            WHEN (p.success_count > 0) THEN 'оплачен'::text
            WHEN ((p.attempt_count > 0) AND (p.error_count = p.attempt_count)) THEN 'ошибка'::text
            ELSE 'ожидает'::text
        END)::lisanov_food.order_pay_status AS pay_status,
    o.description
   FROM (lisanov_food.order_data o
     CROSS JOIN LATERAL ( SELECT count(*) AS attempt_count,
            count(*) FILTER (WHERE (pd.status = 'успех'::lisanov_food.payment_status)) AS success_count,
            count(*) FILTER (WHERE (pd.status = 'ошибка'::lisanov_food.payment_status)) AS error_count
           FROM lisanov_food.payment_data pd
          WHERE (pd.order_id = o.order_id)) p);

CREATE VIEW lisanov_food.order_details AS
 SELECT order_id,
    courier_id,
    client_id,
    address_id,
    restaurant_id,
    order_timestamp,
    delivery_timestamp,
    order_amount,
    commission,
    total_amount,
    status,
    pay_status,
    description
   FROM lisanov_food."order"
 OFFSET 0;

CREATE TABLE lisanov_food.order_structure (
    order_id uuid NOT NULL,
    product_id uuid NOT NULL,
    quantity numeric(12,3) NOT NULL,
    unit_price numeric(12,2) NOT NULL,
    CONSTRAINT order_structure_quantity_check CHECK (((quantity > (0)::numeric) AND (quantity <> 'NaN'::numeric))),
    CONSTRAINT order_structure_unit_price_check CHECK (((unit_price >= (0)::numeric) AND (unit_price <> 'NaN'::numeric)))
);

CREATE VIEW lisanov_food.payment AS
 SELECT p.payment_id,
    p.order_id,
    p.payment_type,
    ((o.order_amount + round((o.order_amount * 0.10), 2)))::numeric(14,2) AS amount,
    p.transaction_reference,
    p.transaction_timestamp,
    p.status
   FROM (lisanov_food.payment_data p
     JOIN lisanov_food.order_data o ON ((o.order_id = p.order_id)));

CREATE VIEW lisanov_food.payment_details AS
 SELECT payment_id,
    order_id,
    payment_type,
    amount,
    transaction_reference,
    transaction_timestamp,
    status
   FROM lisanov_food.payment
 OFFSET 0;

CREATE TABLE lisanov_food.product (
    product_id uuid DEFAULT exts.uuid_generate_v4() NOT NULL,
    product_name character varying(200) NOT NULL,
    product_category_id uuid NOT NULL,
    price numeric(12,2) NOT NULL,
    restaurant_id uuid NOT NULL,
    photo_url text,
    rating numeric(3,2),
    status lisanov_food.product_status NOT NULL,
    description text NOT NULL,
    CONSTRAINT product_description_not_blank CHECK ((btrim(description) <> ''::text)),
    CONSTRAINT product_name_not_blank CHECK ((btrim((product_name)::text) <> ''::text)),
    CONSTRAINT product_photo_url_not_blank CHECK (((photo_url IS NULL) OR (btrim(photo_url) <> ''::text))),
    CONSTRAINT product_price_check CHECK (((price >= (0)::numeric) AND (price <> 'NaN'::numeric))),
    CONSTRAINT product_rating_check CHECK (((rating >= (0)::numeric) AND (rating <= (5)::numeric)))
);

CREATE TABLE lisanov_food.product_category (
    product_category_id uuid DEFAULT exts.uuid_generate_v4() NOT NULL,
    product_category_name character varying(100) NOT NULL,
    CONSTRAINT product_category_name_not_blank CHECK ((btrim((product_category_name)::text) <> ''::text))
);

CREATE TABLE lisanov_food.restaurant (
    restaurant_id uuid DEFAULT exts.uuid_generate_v4() NOT NULL,
    restaurant_name character varying(200) NOT NULL,
    address_id uuid NOT NULL,
    description text NOT NULL,
    work_start time without time zone NOT NULL,
    work_end time without time zone NOT NULL,
    company_details text NOT NULL,
    rating numeric(3,2),
    status lisanov_food.restaurant_status NOT NULL,
    CONSTRAINT restaurant_company_details_not_blank CHECK ((btrim(company_details) <> ''::text)),
    CONSTRAINT restaurant_description_not_blank CHECK ((btrim(description) <> ''::text)),
    CONSTRAINT restaurant_name_not_blank CHECK ((btrim((restaurant_name)::text) <> ''::text)),
    CONSTRAINT restaurant_rating_check CHECK (((rating >= (0)::numeric) AND (rating <= (5)::numeric))),
    CONSTRAINT restaurant_work_hours_check CHECK ((work_end > work_start))
);

CREATE TABLE lisanov_food.review_context (
    review_id uuid NOT NULL,
    order_id uuid NOT NULL,
    entity_type lisanov_food.review_entity_type NOT NULL,
    entity_id uuid NOT NULL,
    CONSTRAINT review_context_order_entity_check CHECK (((entity_type <> 'заказ'::lisanov_food.review_entity_type) OR (entity_id = order_id)))
);

CREATE TABLE lisanov_food.review_data (
    review_id uuid DEFAULT exts.uuid_generate_v4() CONSTRAINT review_review_id_not_null NOT NULL,
    review_timestamp timestamp without time zone DEFAULT LOCALTIMESTAMP CONSTRAINT review_review_timestamp_not_null NOT NULL,
    description text CONSTRAINT review_description_not_null NOT NULL,
    photo_url text,
    rating numeric(3,2) CONSTRAINT review_rating_not_null NOT NULL,
    client_id uuid NOT NULL,
    CONSTRAINT review_description_not_blank CHECK ((btrim(description) <> ''::text)),
    CONSTRAINT review_photo_url_not_blank CHECK (((photo_url IS NULL) OR (btrim(photo_url) <> ''::text))),
    CONSTRAINT review_rating_check CHECK (((rating >= (1)::numeric) AND (rating <= (5)::numeric)))
);

CREATE VIEW lisanov_food.review AS
 SELECT d.review_id,
    d.client_id,
    d.review_timestamp,
    c.entity_id,
    c.entity_type,
    c.order_id,
    d.description,
    d.photo_url,
    d.rating
   FROM (lisanov_food.review_data d
     JOIN lisanov_food.review_context c USING (review_id));

CREATE VIEW lisanov_food.review_details AS
 SELECT review_id,
    client_id,
    review_timestamp,
    entity_id,
    entity_type,
    order_id,
    description,
    photo_url,
    rating
   FROM lisanov_food.review
 OFFSET 0;

ALTER TABLE ONLY lisanov_food."order" ALTER COLUMN order_id SET DEFAULT exts.uuid_generate_v4();

ALTER TABLE ONLY lisanov_food."order" ALTER COLUMN order_timestamp SET DEFAULT LOCALTIMESTAMP;

ALTER TABLE ONLY lisanov_food."order" ALTER COLUMN pay_status SET DEFAULT 'ожидает'::lisanov_food.order_pay_status;

ALTER TABLE ONLY lisanov_food.payment ALTER COLUMN payment_id SET DEFAULT exts.uuid_generate_v4();

ALTER TABLE ONLY lisanov_food.payment ALTER COLUMN transaction_timestamp SET DEFAULT LOCALTIMESTAMP;

ALTER TABLE ONLY lisanov_food.review ALTER COLUMN review_id SET DEFAULT exts.uuid_generate_v4();

ALTER TABLE ONLY lisanov_food.review ALTER COLUMN review_timestamp SET DEFAULT LOCALTIMESTAMP;

ALTER TABLE ONLY lisanov_food.address
    ADD CONSTRAINT address_location_key UNIQUE NULLS NOT DISTINCT (street, house_number, apartment_office);

ALTER TABLE ONLY lisanov_food.address
    ADD CONSTRAINT address_pkey PRIMARY KEY (address_id);

ALTER TABLE ONLY lisanov_food.client_address
    ADD CONSTRAINT client_address_pkey PRIMARY KEY (client_id, address_id);

ALTER TABLE ONLY lisanov_food.client
    ADD CONSTRAINT client_login_key UNIQUE (login);

ALTER TABLE ONLY lisanov_food.client
    ADD CONSTRAINT client_phone_number_key UNIQUE (phone_number);

ALTER TABLE ONLY lisanov_food.client
    ADD CONSTRAINT client_pkey PRIMARY KEY (client_id);

ALTER TABLE ONLY lisanov_food.courier_pay
    ADD CONSTRAINT courier_pay_pkey PRIMARY KEY (year, month, courier_id);

ALTER TABLE ONLY lisanov_food.courier
    ADD CONSTRAINT courier_pkey PRIMARY KEY (courier_id);

ALTER TABLE ONLY lisanov_food.order_data
    ADD CONSTRAINT order_pkey PRIMARY KEY (order_id);

ALTER TABLE ONLY lisanov_food.order_structure
    ADD CONSTRAINT order_structure_pkey PRIMARY KEY (order_id, product_id);

ALTER TABLE ONLY lisanov_food.payment_data
    ADD CONSTRAINT payment_pkey PRIMARY KEY (payment_id);

ALTER TABLE ONLY lisanov_food.payment_data
    ADD CONSTRAINT payment_transaction_reference_key UNIQUE (transaction_reference);

ALTER TABLE ONLY lisanov_food.product_category
    ADD CONSTRAINT product_category_pkey PRIMARY KEY (product_category_id);

ALTER TABLE ONLY lisanov_food.product
    ADD CONSTRAINT product_pkey PRIMARY KEY (product_id);

ALTER TABLE ONLY lisanov_food.restaurant
    ADD CONSTRAINT restaurant_address_key UNIQUE (address_id);

ALTER TABLE ONLY lisanov_food.restaurant
    ADD CONSTRAINT restaurant_pkey PRIMARY KEY (restaurant_id);

ALTER TABLE ONLY lisanov_food.review_context
    ADD CONSTRAINT review_context_order_entity_key UNIQUE (order_id, entity_type, entity_id);

ALTER TABLE ONLY lisanov_food.review_context
    ADD CONSTRAINT review_context_pkey PRIMARY KEY (review_id);

ALTER TABLE ONLY lisanov_food.review_data
    ADD CONSTRAINT review_pkey PRIMARY KEY (review_id);

CREATE UNIQUE INDEX payment_one_success_per_order ON lisanov_food.payment_data USING btree (order_id) WHERE (status = 'успех'::lisanov_food.payment_status);

CREATE INDEX payment_order_idx ON lisanov_food.payment_data USING btree (order_id);

CREATE INDEX review_context_entity_idx ON lisanov_food.review_context USING btree (entity_type, entity_id);

CREATE CONSTRAINT TRIGGER order_consistency_check AFTER INSERT OR UPDATE ON lisanov_food.order_data DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION lisanov_food.check_order_consistency();

CREATE CONSTRAINT TRIGGER order_payment_consistency_check AFTER INSERT OR UPDATE ON lisanov_food.order_data DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION lisanov_food.check_payment_consistency();

CREATE CONSTRAINT TRIGGER order_review_consistency_check AFTER UPDATE ON lisanov_food.order_data DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (((old.order_id IS DISTINCT FROM new.order_id) OR (old.client_id IS DISTINCT FROM new.client_id) OR (old.restaurant_id IS DISTINCT FROM new.restaurant_id))) EXECUTE FUNCTION lisanov_food.check_review_consistency();

CREATE CONSTRAINT TRIGGER order_structure_consistency_check AFTER INSERT OR DELETE OR UPDATE ON lisanov_food.order_structure DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION lisanov_food.check_order_consistency();

CREATE TRIGGER order_structure_prepare BEFORE INSERT OR DELETE OR UPDATE ON lisanov_food.order_structure FOR EACH ROW EXECUTE FUNCTION lisanov_food.prepare_order_structure_change();

CREATE CONSTRAINT TRIGGER order_structure_review_consistency_check AFTER DELETE OR UPDATE ON lisanov_food.order_structure DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION lisanov_food.check_review_consistency();

CREATE TRIGGER order_structure_truncate_check AFTER TRUNCATE ON lisanov_food.order_structure FOR EACH STATEMENT EXECUTE FUNCTION lisanov_food.check_order_consistency();

CREATE TRIGGER order_view_write INSTEAD OF INSERT OR DELETE OR UPDATE ON lisanov_food."order" FOR EACH ROW EXECUTE FUNCTION lisanov_food.write_order_view();

CREATE CONSTRAINT TRIGGER payment_90_consistency_check AFTER INSERT OR DELETE OR UPDATE ON lisanov_food.payment_data DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION lisanov_food.check_payment_consistency();

CREATE TRIGGER payment_prepare BEFORE INSERT OR DELETE OR UPDATE ON lisanov_food.payment_data FOR EACH ROW EXECUTE FUNCTION lisanov_food.prepare_payment_change();

CREATE TRIGGER payment_truncate_check AFTER TRUNCATE ON lisanov_food.payment_data FOR EACH STATEMENT EXECUTE FUNCTION lisanov_food.check_payment_consistency();

CREATE TRIGGER payment_view_write INSTEAD OF INSERT OR DELETE OR UPDATE ON lisanov_food.payment FOR EACH ROW EXECUTE FUNCTION lisanov_food.write_payment_view();

CREATE CONSTRAINT TRIGGER product_restaurant_consistency_check AFTER UPDATE OF restaurant_id ON lisanov_food.product DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN ((old.restaurant_id IS DISTINCT FROM new.restaurant_id)) EXECUTE FUNCTION lisanov_food.check_product_restaurant();

CREATE CONSTRAINT TRIGGER review_consistency_check AFTER INSERT OR DELETE OR UPDATE ON lisanov_food.review_data DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION lisanov_food.check_review_consistency();

CREATE CONSTRAINT TRIGGER review_context_consistency_check AFTER INSERT OR DELETE OR UPDATE ON lisanov_food.review_context DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION lisanov_food.check_review_consistency();

CREATE TRIGGER review_context_prepare BEFORE INSERT OR DELETE OR UPDATE ON lisanov_food.review_context FOR EACH ROW EXECUTE FUNCTION lisanov_food.prepare_review_context_change();

CREATE TRIGGER review_context_rating_change AFTER INSERT OR DELETE OR UPDATE ON lisanov_food.review_context FOR EACH ROW EXECUTE FUNCTION lisanov_food.rating_change();

CREATE TRIGGER review_data_prepare BEFORE INSERT OR DELETE OR UPDATE ON lisanov_food.review_data FOR EACH ROW EXECUTE FUNCTION lisanov_food.prepare_review_data_change();

CREATE TRIGGER review_rating_change AFTER INSERT OR DELETE OR UPDATE ON lisanov_food.review_data FOR EACH ROW EXECUTE FUNCTION lisanov_food.rating_change();

CREATE TRIGGER review_truncate_ratings AFTER TRUNCATE ON lisanov_food.review_data FOR EACH STATEMENT EXECUTE FUNCTION lisanov_food.rating_change();

CREATE TRIGGER review_view_write INSTEAD OF INSERT OR DELETE OR UPDATE ON lisanov_food.review FOR EACH ROW EXECUTE FUNCTION lisanov_food.write_review_view();

ALTER TABLE ONLY lisanov_food.client_address
    ADD CONSTRAINT client_address_address_fk FOREIGN KEY (address_id) REFERENCES lisanov_food.address(address_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.client_address
    ADD CONSTRAINT client_address_client_fk FOREIGN KEY (client_id) REFERENCES lisanov_food.client(client_id) ON DELETE CASCADE;

ALTER TABLE ONLY lisanov_food.courier_pay
    ADD CONSTRAINT courier_pay_courier_fk FOREIGN KEY (courier_id) REFERENCES lisanov_food.courier(courier_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.order_data
    ADD CONSTRAINT order_address_fk FOREIGN KEY (address_id) REFERENCES lisanov_food.address(address_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.order_data
    ADD CONSTRAINT order_client_address_fk FOREIGN KEY (client_id, address_id) REFERENCES lisanov_food.client_address(client_id, address_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.order_data
    ADD CONSTRAINT order_client_fk FOREIGN KEY (client_id) REFERENCES lisanov_food.client(client_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.order_data
    ADD CONSTRAINT order_courier_fk FOREIGN KEY (courier_id) REFERENCES lisanov_food.courier(courier_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.order_data
    ADD CONSTRAINT order_restaurant_fk FOREIGN KEY (restaurant_id) REFERENCES lisanov_food.restaurant(restaurant_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.order_structure
    ADD CONSTRAINT order_structure_order_fk FOREIGN KEY (order_id) REFERENCES lisanov_food.order_data(order_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.order_structure
    ADD CONSTRAINT order_structure_product_fk FOREIGN KEY (product_id) REFERENCES lisanov_food.product(product_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.payment_data
    ADD CONSTRAINT payment_order_fk FOREIGN KEY (order_id) REFERENCES lisanov_food.order_data(order_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.product
    ADD CONSTRAINT product_category_fk FOREIGN KEY (product_category_id) REFERENCES lisanov_food.product_category(product_category_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.product
    ADD CONSTRAINT product_restaurant_fk FOREIGN KEY (restaurant_id) REFERENCES lisanov_food.restaurant(restaurant_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.restaurant
    ADD CONSTRAINT restaurant_address_fk FOREIGN KEY (address_id) REFERENCES lisanov_food.address(address_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.review_data
    ADD CONSTRAINT review_client_fk FOREIGN KEY (client_id) REFERENCES lisanov_food.client(client_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.review_context
    ADD CONSTRAINT review_context_order_fk FOREIGN KEY (order_id) REFERENCES lisanov_food.order_data(order_id) ON DELETE RESTRICT;

ALTER TABLE ONLY lisanov_food.review_context
    ADD CONSTRAINT review_context_review_fk FOREIGN KEY (review_id) REFERENCES lisanov_food.review_data(review_id) DEFERRABLE INITIALLY DEFERRED;

ALTER TABLE ONLY lisanov_food.review_data
    ADD CONSTRAINT review_data_context_fk FOREIGN KEY (review_id) REFERENCES lisanov_food.review_context(review_id) DEFERRABLE INITIALLY DEFERRED;

COMMIT;
