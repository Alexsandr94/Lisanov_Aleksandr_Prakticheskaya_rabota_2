-- FOOD-101–108: итоговая схема для пустой базы; exts.uuid-ossp должен быть установлен.

BEGIN;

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

SET LOCAL search_path = lisanov_food, pg_catalog;

CREATE TABLE client (
    client_id uuid PRIMARY KEY DEFAULT exts.uuid_generate_v4(),
    login varchar(100) NOT NULL CHECK (login ~ '[^[:space:]]') UNIQUE,
    password char(32) NOT NULL CHECK (password::text ~ '^[0-9a-f]{32}$'),
    phone_number varchar(20) NOT NULL CHECK (phone_number ~ '[^[:space:]]') UNIQUE
);

CREATE TABLE address (
    address_id uuid PRIMARY KEY DEFAULT exts.uuid_generate_v4(),
    street varchar(200) NOT NULL CHECK (street ~ '[^[:space:]]'),
    house_number varchar(20) NOT NULL CHECK (house_number ~ '[^[:space:]]'),
    apartment_office varchar(20),
    UNIQUE NULLS NOT DISTINCT (street, house_number, apartment_office)
);

CREATE TABLE client_address (
    client_id uuid REFERENCES client,
    address_id uuid REFERENCES address,
    PRIMARY KEY (client_id, address_id)
);

CREATE TABLE restaurant (
    restaurant_id uuid PRIMARY KEY DEFAULT exts.uuid_generate_v4(),
    restaurant_name varchar(200) NOT NULL CHECK (restaurant_name ~ '[^[:space:]]'),
    address_id uuid NOT NULL UNIQUE REFERENCES address,
    description text NOT NULL CHECK (description ~ '[^[:space:]]'),
    work_start time NOT NULL,
    work_end time NOT NULL CHECK (work_end > work_start),
    inn varchar(12) NOT NULL CHECK (inn ~ '[^[:space:]]'),
    ogrn varchar(15) NOT NULL CHECK (ogrn ~ '[^[:space:]]'),
    bank_account varchar(20) NOT NULL CHECK (bank_account ~ '[^[:space:]]'),
    rating numeric(3,2) CHECK (rating BETWEEN 0 AND 5),
    status restaurant_status NOT NULL
);

CREATE TABLE courier (
    courier_id uuid PRIMARY KEY DEFAULT exts.uuid_generate_v4(),
    last_name varchar(100) NOT NULL CHECK (last_name ~ '[^[:space:]]'),
    first_name varchar(100) NOT NULL CHECK (first_name ~ '[^[:space:]]'),
    middle_name varchar(100) NOT NULL CHECK (middle_name ~ '[^[:space:]]'),
    phone_number varchar(20) NOT NULL CHECK (phone_number ~ '[^[:space:]]'),
    status courier_status NOT NULL,
    hire_date date NOT NULL,
    dismissal_date date,
    coefficient numeric(3,2) NOT NULL DEFAULT 0.10 CHECK (coefficient BETWEEN 0.10 AND 0.50),
    CHECK ((status = 'уволен') = (dismissal_date IS NOT NULL)),
    CHECK (dismissal_date >= hire_date)
);

CREATE TABLE courier_pay (
    year integer, month integer CHECK (month BETWEEN 1 AND 12),
    courier_id uuid REFERENCES courier,
    amount numeric(8,2) NOT NULL CHECK (amount >= 0 AND amount <> 'NaN'),
    coefficient_used numeric(3,2) NOT NULL CHECK (coefficient_used BETWEEN 0.10 AND 0.50),
    PRIMARY KEY (year, month, courier_id)
);

CREATE TABLE product_category (
    product_category_id uuid PRIMARY KEY DEFAULT exts.uuid_generate_v4(),
    product_category_name varchar(100) NOT NULL CHECK (product_category_name ~ '[^[:space:]]')
);

CREATE TABLE product (
    product_id uuid PRIMARY KEY DEFAULT exts.uuid_generate_v4(),
    product_name varchar(200) NOT NULL CHECK (product_name ~ '[^[:space:]]'),
    product_category_id uuid NOT NULL REFERENCES product_category,
    restaurant_id uuid NOT NULL REFERENCES restaurant,
    price numeric(7,2) NOT NULL CHECK (price >= 0 AND price <> 'NaN'),
    photo_url text,
    rating numeric(3,2) CHECK (rating BETWEEN 0 AND 5),
    status product_status NOT NULL,
    description text NOT NULL CHECK (description ~ '[^[:space:]]')
);

CREATE TABLE "order" (
    order_id uuid PRIMARY KEY DEFAULT exts.uuid_generate_v4(),
    client_id uuid NOT NULL REFERENCES client,
    restaurant_id uuid NOT NULL REFERENCES restaurant,
    address_id uuid NOT NULL REFERENCES address,
    courier_id uuid REFERENCES courier,
    order_timestamp timestamp NOT NULL DEFAULT localtimestamp,
    delivery_timestamp timestamp,
    order_amount numeric(10,2) NOT NULL CHECK (order_amount <> 'NaN'),
    commission numeric(10,2) GENERATED ALWAYS AS (round(order_amount * 0.10, 2)) STORED,
    total_amount numeric(11,2) GENERATED ALWAYS AS
        (order_amount + round(order_amount * 0.10, 2)) STORED CHECK (total_amount >= 1000),
    status order_status NOT NULL DEFAULT 'создан',
    pay_status order_pay_status NOT NULL DEFAULT 'ожидает',
    description text,
    FOREIGN KEY (client_id, address_id) REFERENCES client_address,
    CHECK (status NOT IN ('в_доставке','доставлен') OR courier_id IS NOT NULL),
    CHECK ((status = 'доставлен') = (delivery_timestamp IS NOT NULL)),
    CHECK (delivery_timestamp >= order_timestamp)
);

CREATE TABLE order_structure (
    order_id uuid REFERENCES "order",
    product_id uuid REFERENCES product,
    quantity numeric(10,3) NOT NULL CHECK (quantity > 0 AND quantity <> 'NaN'),
    unit_price numeric(7,2) NOT NULL CHECK (unit_price >= 0 AND unit_price <> 'NaN'),
    PRIMARY KEY (order_id, product_id)
);

CREATE TABLE payment (
    payment_id uuid PRIMARY KEY DEFAULT exts.uuid_generate_v4(),
    order_id uuid NOT NULL REFERENCES "order",
    payment_type payment_type NOT NULL,
    amount numeric(11,2) NOT NULL,
    transaction_reference varchar(128) NOT NULL CHECK (transaction_reference ~ '[^[:space:]]') UNIQUE,
    transaction_timestamp timestamp NOT NULL,
    status payment_status NOT NULL
);
CREATE UNIQUE INDEX payment_one_success ON payment(order_id) WHERE status = 'успех';
CREATE INDEX payment_order_idx ON payment(order_id);

CREATE TABLE review (
    review_id uuid PRIMARY KEY DEFAULT exts.uuid_generate_v4(),
    client_id uuid NOT NULL REFERENCES client,
    order_id uuid NOT NULL REFERENCES "order",
    review_timestamp timestamp NOT NULL DEFAULT localtimestamp,
    entity_type review_entity_type NOT NULL,
    entity_id uuid NOT NULL,
    description text NOT NULL CHECK (description ~ '[^[:space:]]'),
    photo_url text,
    rating numeric(3,2) NOT NULL CHECK (rating BETWEEN 1 AND 5),
    UNIQUE (order_id, entity_type, entity_id)
);
CREATE INDEX review_target_idx ON review(entity_type, entity_id);

-- Фиксируем цену меню в момент выбора блюда.
CREATE FUNCTION capture_price() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND NEW.product_id = OLD.product_id THEN
        IF NEW.unit_price IS DISTINCT FROM OLD.unit_price THEN
            RAISE EXCEPTION 'Нельзя изменить цену выбранного блюда' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
    END IF;
    SELECT price INTO NEW.unit_price FROM product WHERE product_id = NEW.product_id;
    RETURN NEW;
END $$;

CREATE TRIGGER item_price BEFORE INSERT OR UPDATE OF product_id, unit_price ON order_structure
FOR EACH ROW EXECUTE FUNCTION capture_price();

-- BR-8.7. Заказ можно создать до первой попытки оплаты.
CREATE FUNCTION payment_change() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food AS $$
DECLARE
    target uuid;
BEGIN
    FOR target IN SELECT DISTINCT id FROM unnest(ARRAY[OLD.order_id, NEW.order_id]) id
                  WHERE id IS NOT NULL ORDER BY id
    LOOP
        PERFORM 1 FROM "order" WHERE order_id = target FOR NO KEY UPDATE;
        UPDATE "order" SET pay_status = (
            SELECT CASE WHEN bool_or(status = 'успех') THEN 'оплачен'
                        WHEN bool_and(status = 'ошибка') THEN 'ошибка'
                        ELSE 'ожидает' END::order_pay_status
            FROM payment WHERE order_id = target
        ) WHERE order_id = target;
    END LOOP;
    RETURN NULL;
END $$;

CREATE TRIGGER payment_status_change AFTER INSERT OR UPDATE OR DELETE ON payment
FOR EACH ROW EXECUTE FUNCTION payment_change();

-- Проверка на границе транзакции позволяет вставить заказ до его позиций.
CREATE FUNCTION check_order() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food AS $$
DECLARE
    o "order"%ROWTYPE;
    expected order_pay_status;
BEGIN
    FOR o IN SELECT * FROM "order" WHERE order_id IN (OLD.order_id, NEW.order_id)
             ORDER BY order_id FOR NO KEY UPDATE
    LOOP
        IF (SELECT sum(round(quantity * unit_price, 2)) FROM order_structure
            WHERE order_id = o.order_id) IS DISTINCT FROM o.order_amount THEN
            RAISE EXCEPTION 'BR-7.10/14: проверьте состав и сумму заказа %', o.order_id;
        END IF;
        IF EXISTS (SELECT FROM order_structure s JOIN product p USING(product_id)
                   WHERE s.order_id = o.order_id AND p.restaurant_id <> o.restaurant_id) THEN
            RAISE EXCEPTION 'BR-7.3: блюдо из другого ресторана';
        END IF;
        IF EXISTS (SELECT FROM payment WHERE order_id = o.order_id AND amount <> o.total_amount) THEN
            RAISE EXCEPTION 'BR-8.4: сумма платежа отличается от итога заказа';
        END IF;
        SELECT CASE WHEN bool_or(status = 'успех') THEN 'оплачен'
                    WHEN bool_and(status = 'ошибка') THEN 'ошибка'
                    ELSE 'ожидает' END INTO expected FROM payment WHERE order_id = o.order_id;
        IF o.status = 'доставлен' AND expected <> 'оплачен' THEN
            RAISE EXCEPTION 'BR-8.1: завершённому заказу нужна успешная оплата';
        END IF;
        IF o.pay_status <> expected THEN
            RAISE EXCEPTION 'BR-8.7: статус оплаты расходится с попытками';
        END IF;
        IF EXISTS (
            SELECT FROM review r WHERE r.order_id = o.order_id AND
            (r.client_id <> o.client_id OR CASE r.entity_type
                WHEN 'заказ' THEN r.entity_id <> o.order_id
                WHEN 'ресторан' THEN r.entity_id <> o.restaurant_id
                WHEN 'блюдо' THEN NOT EXISTS (SELECT FROM order_structure
                    WHERE order_id = o.order_id AND product_id = r.entity_id) END)
        ) THEN
            RAISE EXCEPTION 'BR-9.2: автор или объект отзыва не соответствует заказу';
        END IF;
    END LOOP;
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER validate_order_rows AFTER INSERT OR UPDATE ON "order"
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION check_order();
CREATE CONSTRAINT TRIGGER items_check AFTER INSERT OR UPDATE OR DELETE ON order_structure
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION check_order();
CREATE CONSTRAINT TRIGGER review_check AFTER INSERT OR UPDATE ON review
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION check_order();

CREATE FUNCTION check_restaurant() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food AS $$
BEGIN
    IF EXISTS (SELECT FROM order_structure s JOIN "order" o USING(order_id)
               WHERE s.product_id = NEW.product_id AND o.restaurant_id <> NEW.restaurant_id) THEN
        RAISE EXCEPTION 'BR-7.3: ресторан блюда не совпадает с рестораном заказа';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER product_restaurant BEFORE UPDATE OF restaurant_id ON product
FOR EACH ROW EXECUTE FUNCTION check_restaurant();

-- FOOD-104. Рейтинг передаётся по контракту E.1, до первого отзыва он NULL.
CREATE PROCEDURE add_product(p_restaurant_id uuid, p_product_category_id uuid,
    p_name text, p_price numeric, p_rating numeric, p_status product_status,
    p_description text, p_photo_url text DEFAULT NULL)
LANGUAGE plpgsql SET search_path = pg_catalog, lisanov_food AS $$
BEGIN
    -- Аргумент рейтинга не записываем. Цена при приведении к копейкам может округлиться до нуля.
    IF p_rating NOT BETWEEN 0 AND 5 THEN
        RAISE EXCEPTION 'Рейтинг должен быть от 0 до 5' USING ERRCODE = '23514';
    END IF;
    IF p_price < 0 THEN
        RAISE EXCEPTION 'Цена не может быть отрицательной' USING ERRCODE = '23514';
    END IF;
    INSERT INTO product(restaurant_id, product_category_id, product_name, price,
                        status, description, photo_url)
    VALUES (p_restaurant_id, p_product_category_id, p_name, p_price,
            p_status, p_description, p_photo_url);
END $$;

-- Даже при прямой записи агрегат должен совпадать с отзывами.
CREATE FUNCTION check_rating() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food AS $$
DECLARE
    target uuid;
    kind review_entity_type := TG_ARGV[0];
BEGIN
    IF kind = 'блюдо' THEN
        target := NEW.product_id;
    ELSE
        target := NEW.restaurant_id;
    END IF;
    IF NEW.rating IS DISTINCT FROM (SELECT round(avg(rating), 2) FROM review
                                   WHERE entity_type = kind AND entity_id = target) THEN
        RAISE EXCEPTION 'BR-9.6/7: рейтинг определяется отзывами' USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER product_rating BEFORE INSERT OR UPDATE OF rating ON product
FOR EACH ROW EXECUTE FUNCTION check_rating('блюдо');
CREATE TRIGGER restaurant_rating BEFORE INSERT OR UPDATE OF rating ON restaurant
FOR EACH ROW EXECUTE FUNCTION check_rating('ресторан');

-- FOOD-105. При переносе отзыва затронуты прежняя и новая цели.
CREATE FUNCTION rating_change() RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, lisanov_food AS $$
DECLARE
    target record;
    score numeric;
BEGIN
    FOR target IN
        SELECT * FROM (VALUES (OLD.entity_type, OLD.entity_id),
                              (NEW.entity_type, NEW.entity_id)) AS t(kind, id)
        WHERE kind IN ('блюдо','ресторан') GROUP BY kind, id ORDER BY kind, id
    LOOP
        IF target.kind = 'блюдо' THEN
            PERFORM 1 FROM product WHERE product_id = target.id FOR NO KEY UPDATE;
        ELSE
            PERFORM 1 FROM restaurant WHERE restaurant_id = target.id FOR NO KEY UPDATE;
        END IF;
        SELECT round(avg(rating), 2) INTO score FROM review
        WHERE entity_type = target.kind AND entity_id = target.id;
        IF target.kind = 'блюдо' THEN
            UPDATE product SET rating = score WHERE product_id = target.id;
        ELSE
            UPDATE restaurant SET rating = score WHERE restaurant_id = target.id;
        END IF;
    END LOOP;
    RETURN NULL;
END $$;

CREATE TRIGGER review_rating AFTER INSERT OR UPDATE OR DELETE ON review
FOR EACH ROW
WHEN (current_setting('foodexpress.generating', true) IS DISTINCT FROM 'on')
EXECUTE FUNCTION rating_change();

-- FOOD-103
CREATE PROCEDURE erase_test_data() LANGUAGE sql SET search_path = pg_catalog, lisanov_food AS $$
    -- Все части заказа удаляются одной командой, включая режим IMMEDIATE.
    WITH removed_reviews AS (DELETE FROM review),
         removed_payments AS (DELETE FROM payment),
         removed_items AS (DELETE FROM order_structure)
    DELETE FROM "order";
    DELETE FROM courier_pay;
    DELETE FROM product;
    DELETE FROM product_category;
    DELETE FROM courier;
    DELETE FROM restaurant;
    DELETE FROM client_address;
    DELETE FROM address;
    DELETE FROM client;
$$;

-- FOOD-102. В каждом блоке один ресторан, пять блюд и пять заказов.
CREATE PROCEDURE insert_test_data(value integer)
LANGUAGE plpgsql SET search_path = pg_catalog, lisanov_food
-- Параметр автоматически восстанавливается при выходе из процедуры.
SET foodexpress.generating = 'on' AS $$
DECLARE
    active_drivers uuid[] := '{}';
    clients uuid[] := '{}';
    couriers uuid[] := '{}';
    categories uuid[] := '{}';
    addresses uuid[] := '{}';
    menu uuid[];
    prices numeric[];
    items uuid[];
    portions numeric[];
    id uuid;
    rid uuid;
    oid uuid;
    cid uuid;
    aid uuid;
    target uuid;
    cost numeric;
    subtotal numeric;
    idx integer;
    start_idx integer;
    n integer;
    first_month timestamp := date_trunc('month', localtimestamp) - interval '5 months';
    v_month timestamp;
    ordered timestamp;
    finished timestamp;
    shop_status restaurant_status;
    person_status courier_status;
    state order_status;
    kind review_entity_type;
    people courier_status[] := enum_range(NULL::courier_status);
    shops restaurant_status[] := enum_range(NULL::restaurant_status);
    dishes product_status[] := enum_range(NULL::product_status);
    states order_status[] := enum_range(NULL::order_status);
    methods payment_type[] := enum_range(NULL::payment_type);
    payment_states payment_status[] := enum_range(NULL::payment_status);
    targets review_entity_type[] := enum_range(NULL::review_entity_type);
    batch text := substr(exts.uuid_generate_v4()::text,1,13);
BEGIN
    IF value IS NULL OR value < 1 THEN
        RAISE EXCEPTION 'Количество должно быть положительным';
    END IF;
    FOR i IN 1..value LOOP
        LOOP
            INSERT INTO client(login,password,phone_number)
            VALUES ('user_' || substr(md5(random()::text),1,14), md5(random()::text),
                    '+7' || lpad(floor(random()*1e10)::bigint::text,10,'0'))
            ON CONFLICT DO NOTHING RETURNING client_id INTO id;
            EXIT WHEN FOUND;
        END LOOP;
        clients[i] := id;

        INSERT INTO product_category(product_category_name)
        VALUES ('Категория ' || substr(md5(random()::text),1,1+floor(random()*12)::int))
        RETURNING product_category_id INTO id;
        categories[i] := id;

        person_status := people[1+floor(random()*cardinality(people))::int];
        IF i = 1 THEN person_status := people[array_position(people,'свободен')]; END IF;
        INSERT INTO courier(last_name, first_name, middle_name, phone_number,
                            status, hire_date, dismissal_date)
        VALUES ((ARRAY['Попов','Орлов','Кузнецов','Смирнов'])[1+floor(random()*4)::int],
                (ARRAY['Иван','Артём','Олег','Илья'])[1+floor(random()*4)::int],
                (ARRAY['Игоревич','Петрович','Сергеевич'])[1+floor(random()*3)::int],
                '+7' || lpad(floor(random()*1e10)::bigint::text,10,'0'),
                person_status, first_month::date,
                CASE WHEN person_status='уволен' THEN current_date END)
        RETURNING courier_id INTO id;
        couriers[i] := id;
        IF person_status <> 'уволен' THEN
            active_drivers := array_append(active_drivers,id);
        END IF;
    END LOOP;

    -- Сначала адреса ресторанов, затем блоки из четырёх адресов клиентов.
    FOR i IN 1..5*value LOOP
        INSERT INTO address(street,house_number,apartment_office)
        VALUES ('Улица ' || batch || '-' || i, 1+floor(random()*150)::int,
                CASE WHEN random()<0.8 THEN (1+floor(random()*200)::int)::text END)
        RETURNING address_id INTO id;
        addresses[i] := id;
        IF i > value THEN
            INSERT INTO client_address VALUES (clients[1+(i-value-1)/4],id);
        END IF;
    END LOOP;

    FOR i IN 1..value LOOP
        shop_status := shops[1+floor(random()*cardinality(shops))::int];
        INSERT INTO restaurant(restaurant_name,address_id,description,work_start,work_end,
                               inn,ogrn,bank_account,status)
        VALUES ('Кафе ' || batch || '-' || i, addresses[i], 'Домашняя кухня',
                time '08:00'+random()*interval '3 hours',time '18:00'+random()*interval '4 hours',
                lpad(floor(random()*1e10)::bigint::text,10,'0'),
                lpad(floor(random()*1e13)::bigint::text,13,'0'),
                '40702' || lpad(floor(random()*1e15)::bigint::text,15,'0'),
                shop_status)
        RETURNING restaurant_id INTO rid;

        FOR j IN 1..5 LOOP
            cost := round((250+random()*1150)::numeric,2);
            INSERT INTO product(product_name,product_category_id,restaurant_id,price,
                                photo_url,status,description)
            VALUES ((ARRAY['Борщ','Плов','Салат','Паста','Пицца'])[j],
                    categories[1+floor(random()*value)::int],rid,cost,
                    CASE WHEN random()<0.75 THEN 'https://example.org/menu/' || j || '.jpg' END,
                    dishes[1+floor(random()*cardinality(dishes))::int], 'Порция из меню кафе')
            RETURNING product_id INTO id;
            menu[j] := id;
            prices[j] := cost;
        END LOOP;

        FOR j IN 1..5 LOOP
            idx := 1+floor(random()*value)::int;
            cid := clients[idx];
            aid := addresses[value+4*(idx-1)+1+floor(random()*4)::int];
            n := 1+floor(random()*5)::int;
            -- Циклический обход меню исключает повтор блюда в одном заказе.
            start_idx := floor(random()*5)::int;
            subtotal := 0;
            FOR k IN 1..n LOOP
                idx := 1+(start_idx+k-1)%5;
                items[k] := menu[idx];
                portions[k] := 1+floor(random()*3)::int;
                IF k=n AND subtotal + portions[k]*prices[idx] < 910 THEN
                    portions[k] := ceil((910-subtotal)/prices[idx]);
                END IF;
                subtotal := subtotal + prices[idx]*portions[k];
            END LOOP;

            state := states[1+floor(random()*cardinality(states))::int];
            IF j <= 3 THEN state := states[array_position(states,'доставлен')]; END IF;
            IF state IN ('создан','готовится','в_доставке') THEN
                IF shop_status = 'неактивен' THEN
                    state := states[array_position(states,'отменён')];
                ELSE
                    UPDATE product SET status = 'доступно'
                    WHERE product_id = ANY(items[1:n]) AND status <> 'доступно';
                END IF;
            END IF;
            ordered := first_month + random()*(localtimestamp-first_month);
            finished := CASE WHEN state='доставлен' THEN
                ordered+random()*least(interval '2 hours',localtimestamp-ordered) END;
            -- Одна команда для заказа, позиций и оплаты работает и при IMMEDIATE.
            oid := exts.uuid_generate_v4();
            WITH placed AS (
                INSERT INTO "order"(order_id,client_id,address_id,restaurant_id,courier_id,
                                    order_timestamp,delivery_timestamp,status,order_amount,pay_status)
                VALUES (oid,cid,aid,rid,
                        CASE WHEN state IN ('создан','готовится','в_доставке')
                             THEN active_drivers[1+floor(random()*cardinality(active_drivers))::int]
                             ELSE couriers[1+floor(random()*value)::int] END,
                        ordered,finished,state,subtotal,'оплачен')
                RETURNING order_id,total_amount
            ), lines AS (
                INSERT INTO order_structure(order_id,product_id,quantity,unit_price)
                SELECT order_id,items[pos],portions[pos],prices[1+(start_idx+pos-1)%5]
                FROM placed CROSS JOIN generate_series(1,n) pos
            )
            INSERT INTO payment(order_id,payment_type,amount,transaction_reference,
                                transaction_timestamp,status)
            SELECT order_id,methods[1+floor(random()*cardinality(methods))::int],total_amount,
                   'test-' || order_id,ordered,payment_states[array_position(payment_states,'успех')]
            FROM placed;

            -- Пять отзывов на три доставленных заказа. На первые два ещё и отзыв о заказе.
            IF j <= 3 THEN
                FOR k IN 1..(CASE WHEN j=3 THEN 1 ELSE 2 END) LOOP
                    kind := targets[CASE WHEN k=2 THEN array_position(targets,'заказ')
                                       WHEN j=1 THEN array_position(targets,'блюдо')
                                       ELSE array_position(targets,'ресторан') END];
                    target := CASE kind WHEN 'блюдо' THEN items[1+floor(random()*n)::int]
                                        WHEN 'ресторан' THEN rid ELSE oid END;
                    INSERT INTO review(client_id,order_id,review_timestamp,entity_type,
                                       entity_id,description,photo_url,rating)
                    VALUES (cid,oid,finished+random()*(localtimestamp-finished),kind,target,
                            'Отзыв ' || substr(md5(random()::text),1,12),
                            CASE WHEN random()<0.5 THEN 'https://example.org/review/' || oid END,
                            1+floor(random()*5)::int);
                END LOOP;
            END IF;
        END LOOP;
    END LOOP;
    -- Раздел 10 samples/all_examples.sql. Обрабатываем только новые заказы.
    WITH scores AS (
        SELECT r.entity_id, round(avg(r.rating),2) AS score
        FROM review r JOIN "order" o USING(order_id)
        WHERE o.client_id = ANY(clients) AND r.entity_type='блюдо'
        GROUP BY r.entity_id
    )
    UPDATE product p SET rating=s.score FROM scores s WHERE p.product_id=s.entity_id;

    WITH scores AS (
        SELECT r.entity_id, round(avg(r.rating),2) AS score
        FROM review r JOIN "order" o USING(order_id)
        WHERE o.client_id = ANY(clients) AND r.entity_type='ресторан'
        GROUP BY r.entity_id
    )
    UPDATE restaurant t SET rating=s.score FROM scores s WHERE t.restaurant_id=s.entity_id;

    -- История начислений только для созданных этим вызовом курьеров.
    FOR v_m IN 0..5 LOOP
        v_month := first_month + v_m * interval '1 month';
        WITH totals AS MATERIALIZED (
            SELECT c.courier_id, c.coefficient,
                   count(o.order_id) AS delivery_count,
                   coalesce(sum(o.commission), 0) AS commission_sum
            FROM lisanov_food.courier AS c
            LEFT JOIN lisanov_food."order" AS o
              ON o.courier_id = c.courier_id
             AND o.status = 'доставлен'
             AND o.order_timestamp >= v_month
             AND o.order_timestamp < v_month + interval '1 month'
            WHERE c.courier_id = ANY(couriers)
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

-- FOOD-107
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
               coalesce(sum(o.commission), 0::numeric) AS commission_sum
        FROM lisanov_food.courier AS c
        LEFT JOIN lisanov_food.courier_pay AS cp
          ON cp.courier_id = c.courier_id
         AND cp.year = v_year
         AND cp.month = v_month_number
        LEFT JOIN lisanov_food."order" AS o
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

-- FOOD-108
CREATE VIEW lisanov_food.how_much_money AS
 WITH RECURSIVE order_totals AS MATERIALIZED (
         SELECT (date_trunc('month'::text, o.order_timestamp))::date AS month_start,
            sum(o.order_amount) AS sum_no_commission,
            sum(o.total_amount) AS sum_with_commission
           FROM lisanov_food."order" o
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
            CASE WHEN ot.month_start IS NULL THEN 0 ELSE coalesce(pt.amount,0) END AS courier_pay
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


-- FOOD-106. Случайный выбор только среди лидеров.
CREATE FUNCTION lisanov_food.get_statistic() RETURNS TABLE(restaurant_name text, best_product_name text, total_amount numeric, avg_amount numeric, best_user text)
    LANGUAGE sql
    SET search_path TO 'pg_catalog', 'lisanov_food'
    AS $$

    WITH delivered AS MATERIALIZED (
        SELECT o.order_id, o.restaurant_id, o.client_id,
               o.total_amount
        FROM lisanov_food."order" AS o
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

        SELECT restaurant_id, (array_agg(product_id))[CASE WHEN count(*)=1 THEN 1 ELSE 1+floor(random()*count(*))::int END] AS product_id
        FROM product_totals JOIN (
            SELECT restaurant_id, max(quantity) AS quantity FROM product_totals GROUP BY restaurant_id
        ) leaders USING (restaurant_id, quantity)
        GROUP BY restaurant_id
    ), client_totals AS (
        SELECT restaurant_id, client_id, count(*) AS orders
        FROM delivered GROUP BY restaurant_id, client_id
    ), best_clients AS (
        SELECT restaurant_id, (array_agg(client_id))[CASE WHEN count(*)=1 THEN 1 ELSE 1+floor(random()*count(*))::int END] AS client_id
        FROM client_totals JOIN (
            SELECT restaurant_id, max(orders) AS orders FROM client_totals GROUP BY restaurant_id
        ) leaders USING (restaurant_id, orders)
        GROUP BY restaurant_id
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
COMMIT;
