-- FOOD-101: автор отзыва хранится отдельно от его контекста заказа.
-- Две части связаны общим PK и взаимными отложенными FK: соединение без потерь.
-- Выполняется один раз после 14_strict_3nf.sql, в общей транзакции.
BEGIN;

DO $guard$
BEGIN
    IF to_regclass('lisanov_food.review_context') IS NOT NULL
       OR NOT EXISTS (
           SELECT 1 FROM information_schema.columns
           WHERE table_schema = 'lisanov_food' AND table_name = 'review_data'
             AND column_name = 'order_id'
       ) OR EXISTS (
           SELECT 1 FROM information_schema.columns
           WHERE table_schema = 'lisanov_food' AND table_name = 'review_data'
             AND column_name = 'client_id'
       ) THEN
        RAISE EXCEPTION 'FOOD-101: ожидается структура отзывов после файла 14; миграция уже выполнена либо схема отличается'
            USING ERRCODE = '55000';
    END IF;
END;
$guard$;

LOCK TABLE lisanov_food.review_data, lisanov_food.order_data IN ACCESS EXCLUSIVE MODE;
SET CONSTRAINTS ALL IMMEDIATE;
DROP VIEW lisanov_food.review_details;
DROP VIEW lisanov_food.review;
DROP TRIGGER review_prepare ON lisanov_food.review_data;
DROP TRIGGER review_consistency_check ON lisanov_food.review_data;
DROP TRIGGER review_rating_change ON lisanov_food.review_data;
DROP TRIGGER review_truncate_ratings ON lisanov_food.review_data;
DROP FUNCTION lisanov_food.prepare_review_change();

-- Автор переносится из прежнего логического представления без изменения UUID.
ALTER TABLE lisanov_food.review_data ADD COLUMN client_id uuid;
UPDATE lisanov_food.review_data AS r
SET client_id = o.client_id
FROM lisanov_food.order_data AS o
WHERE o.order_id = r.order_id;
ALTER TABLE lisanov_food.review_data
    ALTER COLUMN client_id SET NOT NULL,
    ADD CONSTRAINT review_client_fk FOREIGN KEY (client_id)
        REFERENCES lisanov_food.client (client_id) ON DELETE RESTRICT;

CREATE TABLE lisanov_food.review_context (
    review_id uuid PRIMARY KEY,
    order_id uuid NOT NULL,
    entity_type lisanov_food.review_entity_type NOT NULL,
    entity_id uuid NOT NULL,
    CONSTRAINT review_context_order_fk FOREIGN KEY (order_id)
        REFERENCES lisanov_food.order_data (order_id) ON DELETE RESTRICT,
    CONSTRAINT review_context_review_fk FOREIGN KEY (review_id)
        REFERENCES lisanov_food.review_data (review_id)
        DEFERRABLE INITIALLY DEFERRED,
    CONSTRAINT review_context_order_entity_key UNIQUE (order_id, entity_type, entity_id),
    CONSTRAINT review_context_order_entity_check
        CHECK (entity_type <> 'заказ' OR entity_id = order_id)
);

INSERT INTO lisanov_food.review_context (review_id, order_id, entity_type, entity_id)
SELECT review_id, order_id, entity_type, entity_id FROM lisanov_food.review_data;

-- Обратный FK запрещает сохранение основной строки без её контекста.
-- NO ACTION с обеих сторон позволяет изменить/удалить обе части в одной операции.
ALTER TABLE lisanov_food.review_data
    ADD CONSTRAINT review_data_context_fk FOREIGN KEY (review_id)
        REFERENCES lisanov_food.review_context (review_id)
        DEFERRABLE INITIALLY DEFERRED,
    DROP COLUMN order_id,
    DROP COLUMN entity_type,
    DROP COLUMN entity_id;

CREATE INDEX review_context_entity_idx
    ON lisanov_food.review_context (entity_type, entity_id);

COMMENT ON TABLE lisanov_food.review_data IS
    'Отзыв и его сохранённый автор; прямой review_client_fk. Контекст заказа — в обязательной парной review_context.';
COMMENT ON TABLE lisanov_food.review_context IS
    'Заказ и оцениваемый объект отзыва. Общий PK и взаимные FK с review_data обеспечивают связь 1:1 без потери строк.';

SET CONSTRAINTS ALL DEFERRED;

-- Общий порядок блокировок: блюда/рестораны, затем заказы, UUID по возрастанию.
-- UPDATE прежним значением сохраняет защиту от устаревшего снимка REPEATABLE READ.
CREATE FUNCTION lisanov_food.lock_review_targets(
    p_order_ids uuid[],
    p_entity_types lisanov_food.review_entity_type[],
    p_entity_ids uuid[]
)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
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
        -- Старую цель могли удалить в этой же транзакции вместе с её составом.
        -- Валидность новой цели проверяется отдельно после получения блокировок.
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

CREATE FUNCTION lisanov_food.prepare_review_data_change()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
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

    -- Пока ожидали блокировку, контекст мог перейти к другой цели.
    -- Не допускаем пересчёта по устаревшему набору заблокированных объектов.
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

CREATE FUNCTION lisanov_food.prepare_review_context_change()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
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

CREATE TRIGGER review_data_prepare
BEFORE INSERT OR UPDATE OR DELETE ON lisanov_food.review_data
FOR EACH ROW EXECUTE FUNCTION lisanov_food.prepare_review_data_change();
CREATE TRIGGER review_context_prepare
BEFORE INSERT OR UPDATE OR DELETE ON lisanov_food.review_context
FOR EACH ROW EXECUTE FUNCTION lisanov_food.prepare_review_context_change();

-- Проверяются автор и принадлежность объекта заказу после любых изменений
-- частей отзыва, самого заказа и его состава. Непарные строки запрещают FK.
CREATE OR REPLACE FUNCTION lisanov_food.check_review_consistency()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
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

CREATE CONSTRAINT TRIGGER review_consistency_check
AFTER INSERT OR UPDATE OR DELETE ON lisanov_food.review_data
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION lisanov_food.check_review_consistency();
CREATE CONSTRAINT TRIGGER review_context_consistency_check
AFTER INSERT OR UPDATE OR DELETE ON lisanov_food.review_context
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION lisanov_food.check_review_consistency();

-- Действующие order_review_consistency_check и order_structure_review_consistency_check
-- уже вызывают эту функцию и сохраняются без изменения.

CREATE OR REPLACE FUNCTION lisanov_food.rating_change()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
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

CREATE TRIGGER review_rating_change
AFTER INSERT OR UPDATE OR DELETE ON lisanov_food.review_data
FOR EACH ROW EXECUTE FUNCTION lisanov_food.rating_change();
CREATE TRIGGER review_context_rating_change
AFTER INSERT OR UPDATE OR DELETE ON lisanov_food.review_context
FOR EACH ROW EXECUTE FUNCTION lisanov_food.rating_change();
-- Взаимные FK требуют очищать обе части вместе; достаточно одного reset-триггера.
CREATE TRIGGER review_truncate_ratings
AFTER TRUNCATE ON lisanov_food.review_data
FOR EACH STATEMENT EXECUTE FUNCTION lisanov_food.rating_change();

-- Исходная сущность review собирается без потерь из двух отношений 3НФ.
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
FROM lisanov_food.review_data AS d
JOIN lisanov_food.review_context AS c USING (review_id);

ALTER VIEW lisanov_food.review ALTER COLUMN review_id SET DEFAULT exts.uuid_generate_v4();
ALTER VIEW lisanov_food.review ALTER COLUMN review_timestamp SET DEFAULT localtimestamp;

CREATE OR REPLACE FUNCTION lisanov_food.write_review_view()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, lisanov_food
AS $$
DECLARE
    v_current record;
    v_result record;
    v_client_id uuid;
    v_expected_client_id uuid;
    v_count bigint;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        -- Один порядок блокировок для всех изменений через представление.
        -- Проверка после ожидания видит обе актуальные части строки и
        -- не позволяет старому снимку представления затереть новые данные.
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
        -- Обе части меняются одним SQL-оператором: взаимные FK проверяются
        -- после его завершения даже при SET CONSTRAINTS ALL IMMEDIATE.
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

    -- Сохраняем удобство SQL-интерфейса из файла 14: пропуск/NULL автора
    -- означает клиента заказа. При переносе отзыва на другой заказ старое
    -- значение NEW.client_id, унаследованное от OLD, также заменяется.
    -- В остальных случаях явно переданный автор сохраняется и проверяется.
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

    -- BEFORE-триггеры базовых отношений уже заблокировали заказ. Повторная
    -- проверка закрывает изменение его клиента между чтением и блокировкой.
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

CREATE TRIGGER review_view_write
INSTEAD OF INSERT OR UPDATE OR DELETE ON lisanov_food.review
FOR EACH ROW EXECUTE FUNCTION lisanov_food.write_review_view();

CREATE VIEW lisanov_food.review_details AS
SELECT * FROM lisanov_food.review OFFSET 0;

COMMENT ON VIEW lisanov_food.review IS
    'Совместимый интерфейс отзывов: соединение review_data и review_context по общему UUID. Автор хранится в review_data с прямым FK на client; заказ хранится в review_context с прямым FK на order_data. INSERT/UPDATE/DELETE атомарно изменяют обе части.';
COMMENT ON VIEW lisanov_food.review_details IS
    'Отзывы с автором и контекстом; соединение нормализованных таблиц без потерь, только для чтения.';

-- FOOD-102/103: генерация и очистка обеих нормализованных частей отзыва.

CREATE OR REPLACE PROCEDURE lisanov_food.erase_test_data()
LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food
AS $$
BEGIN
    -- Все связанные таблицы очищаются одной командой. CASCADE не нужен:
    -- посторонние таблицы вне проекта не включаются в очистку автоматически.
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

        -- Обе части отзыва записываются одним SQL-оператором.
        -- review_id создаётся DEFAULT через exts.uuid_generate_v4().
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

COMMIT;
