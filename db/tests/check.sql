-- Запускать в отдельной проверочной базе под inspector, с ON_ERROR_STOP.
BEGIN;
SET LOCAL search_path = lisanov_food, exts;
SET LOCAL plpgsql.check_asserts = on;
DO $$
BEGIN
    ASSERT current_user = 'inspector';
    ASSERT (SELECT count(*) FROM information_schema.tables
            WHERE table_schema='lisanov_food' AND table_type='BASE TABLE')=12;
    ASSERT (SELECT count(*) FROM pg_catalog.pg_tables WHERE schemaname='lisanov_food')=12;
    ASSERT (SELECT count(*) FROM pg_type WHERE typnamespace='lisanov_food'::regnamespace AND typtype='e')=8;
    ASSERT (SELECT count(*) FROM pg_constraint WHERE connamespace='lisanov_food'::regnamespace AND contype='f')=16;
    ASSERT NOT EXISTS (SELECT FROM information_schema.columns WHERE table_schema='lisanov_food'
                       AND right(column_name,3)='_id' AND data_type<>'uuid');
    ASSERT NOT EXISTS (SELECT FROM information_schema.sequences WHERE sequence_schema='lisanov_food');
END $$;
CALL erase_test_data();
CALL erase_test_data();
CALL insert_test_data(10);
SET CONSTRAINTS ALL IMMEDIATE;
DO $$
BEGIN
    ASSERT current_setting('foodexpress.generating',true) IS DISTINCT FROM 'on';
    ASSERT NOT EXISTS (SELECT FROM "order" o JOIN courier c USING(courier_id)
                       WHERE o.status IN ('создан','готовится','в_доставке') AND c.status='уволен');
    ASSERT NOT EXISTS (
        SELECT FROM "order" o JOIN restaurant r USING(restaurant_id)
        JOIN order_structure s USING(order_id) JOIN product p USING(product_id)
        WHERE o.status IN ('создан','готовится','в_доставке')
          AND (r.status <> 'активен' OR p.status <> 'доступно'));
    ASSERT NOT EXISTS (SELECT FROM pg_tables WHERE schemaname='lisanov_food'
                       AND has_table_privilege(current_user,format('%I.%I',schemaname,tablename),'TRUNCATE'));
    ASSERT (SELECT count(*) FROM client)=10 AND (SELECT count(*) FROM courier)=10;
    ASSERT (SELECT count(*) FROM restaurant)=10 AND (SELECT count(*) FROM product_category)=10;
    ASSERT (SELECT count(*) FROM address)=50 AND (SELECT count(*) FROM client_address)=40;
    ASSERT (SELECT count(*) FROM "order")=50 AND (SELECT count(*) FROM order_structure)>=50;
    ASSERT (SELECT count(*) FROM product)=50 AND (SELECT count(*) FROM review)=50;
    ASSERT (SELECT count(*) FROM payment)=50 AND (SELECT count(*) FROM courier_pay)=60;
    ASSERT EXISTS (SELECT FROM courier WHERE status<>'уволен');
    ASSERT NOT EXISTS (SELECT FROM client WHERE password !~ '^[0-9a-f]{32}$' OR login='' OR phone_number='');
    ASSERT NOT EXISTS (SELECT FROM "order" WHERE courier_id IS NULL OR total_amount<1000
        OR commission<>round(order_amount*0.10,2) OR total_amount<>order_amount+commission
        OR pay_status<>'оплачен' OR delivery_timestamp<order_timestamp);
    ASSERT NOT EXISTS (SELECT FROM "order" o LEFT JOIN payment p ON p.order_id=o.order_id
        AND p.status='успех' GROUP BY o.order_id HAVING count(p.payment_id)<>1);
    ASSERT NOT EXISTS (SELECT FROM payment p JOIN "order" o USING(order_id) WHERE p.amount<>o.total_amount);
    ASSERT NOT EXISTS (SELECT FROM order_structure s JOIN product p USING(product_id)
        JOIN "order" o USING(order_id) WHERE p.restaurant_id<>o.restaurant_id);
    ASSERT NOT EXISTS (SELECT FROM product p WHERE p.rating IS DISTINCT FROM
        (SELECT round(avg(rating),2) FROM review WHERE entity_type='блюдо' AND entity_id=p.product_id));
    ASSERT NOT EXISTS (SELECT FROM restaurant p WHERE p.rating IS DISTINCT FROM
        (SELECT round(avg(rating),2) FROM review WHERE entity_type='ресторан' AND entity_id=p.restaurant_id));
    ASSERT (SELECT count(*) FROM get_statistic())=10;
    ASSERT NOT EXISTS (SELECT FROM get_statistic() WHERE total_amount<avg_amount
                       OR best_user IS NULL OR best_product_name IS NULL);
    ASSERT NOT EXISTS (SELECT FROM how_much_money WHERE net_profit<>commission-courier_pay
                       OR commission<>sum_with_commission-sum_no_commission);
END $$;
-- Сравнение из раздела H протокола преподавателя.
EXPLAIN ANALYZE
SELECT c.courier_id,
       (SELECT count(*) FROM "order" o WHERE o.courier_id = c.courier_id AND o.status = 'доставлен') AS cnt,
       (SELECT coalesce(sum(commission), 0) FROM "order" o WHERE o.courier_id = c.courier_id AND o.status = 'доставлен') AS commission_sum
FROM courier c;

EXPLAIN ANALYZE
SELECT c.courier_id,
       count(o.order_id) AS cnt,
       coalesce(sum(o.commission), 0) AS commission_sum
FROM courier c
LEFT JOIN "order" o ON o.courier_id = c.courier_id AND o.status = 'доставлен'
GROUP BY c.courier_id;
EXPLAIN ANALYZE SELECT * FROM get_statistic();
SET CONSTRAINTS ALL DEFERRED;
DO $$
BEGIN
    FOR i IN 1..10 LOOP CALL insert_test_data(10); END LOOP;
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
CREATE TEMP TABLE initial_pay ON COMMIT DROP AS SELECT * FROM courier_pay;
CREATE TEMP TABLE dismissed ON COMMIT DROP AS SELECT courier_id,coefficient FROM courier WHERE status='уволен';
CALL courier_salary();
CALL courier_salary();
DO $$
BEGIN
    ASSERT (SELECT count(*) FROM "order")=550;
    ASSERT (SELECT count(*) FROM courier_pay)=660;
    ASSERT NOT EXISTS (SELECT * FROM initial_pay EXCEPT SELECT * FROM courier_pay);
    ASSERT NOT EXISTS (SELECT * FROM dismissed EXCEPT SELECT courier_id,coefficient FROM courier);
    ASSERT NOT EXISTS (
        SELECT FROM courier_pay cp LEFT JOIN (
            SELECT courier_id, extract(year FROM order_timestamp) y, extract(month FROM order_timestamp) m,
                   sum(commission) AS fees FROM "order" WHERE status='доставлен' GROUP BY 1,2,3
        ) t ON t.courier_id=cp.courier_id AND t.y=cp.year AND t.m=cp.month
        WHERE cp.amount<>round(coalesce(t.fees,0)*cp.coefficient_used,2));
END $$;
CALL erase_test_data();
DO $$
DECLARE
    r record;
    empty_table boolean;
BEGIN
    FOR r IN SELECT tablename FROM pg_tables WHERE schemaname='lisanov_food' LOOP
        EXECUTE format('SELECT NOT EXISTS (SELECT FROM lisanov_food.%I)',r.tablename) INTO empty_table;
        ASSERT empty_table;
    END LOOP;
END $$;

-- Контрольная выборка с пропущенным месяцем, дробным количеством и неоплаченным заказом.
SET CONSTRAINTS ALL DEFERRED;
CALL insert_test_data(1);
SET CONSTRAINTS ALL IMMEDIATE;
WITH removed_reviews AS (DELETE FROM review),
     removed_payments AS (DELETE FROM payment),
     removed_items AS (DELETE FROM order_structure)
DELETE FROM "order";
DELETE FROM courier_pay;
DELETE FROM product;
DO $$
DECLARE
    rid uuid; cat uuid; pid uuid; cid uuid; aid uuid; courier_key uuid;
    other_client uuid; oid uuid; rev uuid; first_review uuid;
BEGIN
    SELECT restaurant_id INTO rid FROM restaurant;
    SELECT product_category_id INTO cat FROM product_category;
    SELECT client_id,address_id INTO cid,aid FROM client_address LIMIT 1;
    SELECT courier_id INTO courier_key FROM courier;
    CALL add_product(rid,cat,'Тестовое блюдо',1820,4.5,'доступно','Описание');
    SELECT product_id INTO STRICT pid FROM product WHERE rating IS NULL;
    BEGIN
        UPDATE client SET password='abc';
        ASSERT false;
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN
        UPDATE client SET login='  ';
        ASSERT false;
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN
        UPDATE client SET phone_number='';
        ASSERT false;
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN
        UPDATE product SET rating=5;
        ASSERT false;
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN
        UPDATE restaurant SET rating=1;
        ASSERT false;
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN
        CALL add_product(rid,cat,'Ошибка',1,8,'доступно','Описание');
        ASSERT false;
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN
        CALL add_product(rid,cat,'Ошибка',-0.001,NULL,'доступно','Описание');
        ASSERT false;
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN
        CALL add_product(rid,cat,' ',1,NULL,'доступно','Описание');
        ASSERT false;
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN
        CALL add_product(rid,cat,'Ошибка',-1,NULL,'доступно','Описание');
        ASSERT false;
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN
        CALL add_product(exts.uuid_generate_v4(),cat,'Ошибка',1,NULL,'доступно','Описание');
        ASSERT false;
    EXCEPTION WHEN foreign_key_violation THEN NULL; END;
    BEGIN
        CALL add_product(rid,exts.uuid_generate_v4(),'Ошибка',1,NULL,'доступно','Описание');
        ASSERT false;
    EXCEPTION WHEN foreign_key_violation THEN NULL; END;
    BEGIN
        INSERT INTO "order"(client_id,restaurant_id,address_id,order_amount) VALUES(cid,rid,aid,909.08);
        ASSERT false;
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN
        INSERT INTO "order"(client_id,restaurant_id,address_id,order_amount)
        SELECT cid,rid,address_id,910 FROM restaurant;
        ASSERT false;
    EXCEPTION WHEN foreign_key_violation THEN NULL; END;

    FOR i IN 1..3 LOOP
        SET CONSTRAINTS ALL DEFERRED;
        INSERT INTO "order"(client_id,restaurant_id,address_id,order_amount,order_timestamp)
        VALUES(cid,rid,aid,910,date_trunc('month',current_date) -
               CASE WHEN i=1 THEN interval '2 months' ELSE interval '0' END)
        RETURNING order_id INTO oid;
        INSERT INTO order_structure(order_id,product_id,quantity) VALUES(oid,pid,0.5);
        SET CONSTRAINTS ALL IMMEDIATE;
        ASSERT (SELECT courier_id IS NULL AND pay_status='ожидает' AND total_amount=1001
                FROM "order" WHERE order_id=oid);
        INSERT INTO payment(order_id,payment_type,amount,transaction_reference,transaction_timestamp,status)
        VALUES(oid,'карта',1001,'fail'||i,localtimestamp,'ошибка');
        ASSERT (SELECT pay_status='ошибка' FROM "order" WHERE order_id=oid);
        INSERT INTO payment(order_id,payment_type,amount,transaction_reference,transaction_timestamp,status)
        VALUES(oid,'наличные',1001,'ok'||i,localtimestamp,'успех');
        ASSERT (SELECT pay_status='оплачен' FROM "order" WHERE order_id=oid);
        BEGIN
            INSERT INTO payment(order_id,payment_type,amount,transaction_reference,transaction_timestamp,status)
            VALUES(oid,'карта',1001,'dup'||i,localtimestamp,'успех');
            ASSERT false;
        EXCEPTION WHEN unique_violation THEN NULL; END;
        UPDATE "order" SET courier_id=courier_key,status='доставлен',delivery_timestamp=order_timestamp
        WHERE order_id=oid;
        INSERT INTO review(client_id,order_id,entity_type,entity_id,description,rating)
        VALUES(cid,oid,'блюдо',pid,'Тест',i+2) RETURNING review_id INTO rev;
        IF i=1 THEN first_review:=rev; END IF;
    END LOOP;
    -- Проверяем BR-9.2 с существующим клиентом, которому доступен тот же адрес.
    INSERT INTO client(login,password,phone_number)
    VALUES ('second_client',md5(random()::text),'+70000000002') RETURNING client_id INTO other_client;
    INSERT INTO client_address VALUES (other_client,aid);
    BEGIN
        UPDATE review SET client_id=other_client WHERE review_id=rev;
        ASSERT false;
    EXCEPTION WHEN raise_exception THEN ASSERT SQLERRM LIKE 'BR-9.2%'; END;
    BEGIN
        UPDATE "order" SET client_id=other_client WHERE order_id=oid;
        ASSERT false;
    EXCEPTION WHEN raise_exception THEN ASSERT SQLERRM LIKE 'BR-9.2%'; END;
    DELETE FROM client_address WHERE client_id=other_client;
    DELETE FROM client WHERE client_id=other_client;

    -- Две попытки на один заказ. Даже сумма неуспешной попытки обязательна.
    ASSERT (SELECT count(*)=2 AND bool_and(amount=1001) FROM payment WHERE order_id=oid);
    BEGIN
        UPDATE payment SET amount=1000 WHERE order_id=oid AND status='ошибка';
        ASSERT false;
    EXCEPTION WHEN raise_exception THEN ASSERT SQLERRM LIKE 'BR-8.4%'; END;
    BEGIN
        SET CONSTRAINTS ALL DEFERRED;
        UPDATE order_structure SET quantity=1 WHERE order_id=oid;
        UPDATE "order" SET order_amount=1820 WHERE order_id=oid;
        SET CONSTRAINTS ALL IMMEDIATE;
        ASSERT false;
    EXCEPTION WHEN raise_exception THEN ASSERT SQLERRM LIKE 'BR-8.4%'; END;
    ASSERT (SELECT total_amount=1001 FROM "order" WHERE order_id=oid);
    ASSERT (SELECT rating=4 FROM product);
    BEGIN
        UPDATE product SET rating=NULL;
        ASSERT false;
    EXCEPTION WHEN check_violation THEN NULL; END;
    DELETE FROM review WHERE review_id=first_review;
    ASSERT (SELECT rating=4.5 FROM product);
    UPDATE review SET entity_type='ресторан',entity_id=rid WHERE review_id=rev;
    ASSERT (SELECT rating=4 FROM product) AND (SELECT rating=5 FROM restaurant);
    UPDATE review SET entity_type='заказ',entity_id=oid WHERE review_id=rev;
    ASSERT (SELECT rating IS NULL FROM restaurant);
    DELETE FROM review;
    ASSERT (SELECT rating IS NULL FROM product);
    ASSERT (SELECT count(*) FROM how_much_money)=3;
    ASSERT (SELECT net_profit=0 AND prev_commission=91 AND commission_diff=-91
            FROM how_much_money ORDER BY year_month OFFSET 1 LIMIT 1);
    ASSERT (SELECT total_amount=3003 AND avg_amount=1001 AND best_product_name='Тестовое блюдо'
            AND best_user=(SELECT login FROM client) FROM get_statistic());
END $$;
-- Проверяем переходы коэффициентов на реальных заказах, не меняя их историю.
DO $$
DECLARE
    r uuid; p uuid; c uuid; a uuid; driver uuid; k integer; n integer;
    thresholds integer[] := ARRAY[0,150,151,250,251,500,501];
    rates numeric[] := ARRAY[0.1,0.1,0.2,0.2,0.3,0.3,0.5];
    previous integer := 0;
BEGIN
    SELECT restaurant_id,product_id INTO r,p FROM product;
    SELECT client_id,address_id INTO c,a FROM client_address LIMIT 1;
    INSERT INTO courier(last_name,first_name,middle_name,phone_number,status,hire_date,coefficient)
    VALUES('Лебедев','Пётр','Иванович','+70000000001','свободен',current_date,0.2)
    RETURNING courier_id INTO driver;

    FOR k IN 1..cardinality(thresholds) LOOP
        n := thresholds[k];
        SET CONSTRAINTS ALL DEFERRED;
        WITH batch AS (
            INSERT INTO "order"(client_id,restaurant_id,address_id,courier_id,order_amount,status,delivery_timestamp)
            SELECT c,r,a,driver,910,'доставлен',localtimestamp FROM generate_series(previous+1,n)
            RETURNING order_id,total_amount
        ), lines AS (
            INSERT INTO order_structure(order_id,product_id,quantity)
            SELECT order_id,p,0.5 FROM batch
        )
        INSERT INTO payment(order_id,payment_type,amount,transaction_reference,transaction_timestamp,status)
        SELECT order_id,'карта',total_amount,order_id::text,localtimestamp,'успех' FROM batch;
        SET CONSTRAINTS ALL IMMEDIATE;
        CALL courier_salary();
        ASSERT (SELECT coefficient=rates[k] FROM courier WHERE courier_id=driver);
        ASSERT (SELECT amount=round(n*91*0.2,2) AND coefficient_used=0.2
                FROM courier_pay WHERE courier_id=driver);
        previous:=n;
    END LOOP;
    UPDATE courier SET status='уволен',dismissal_date=current_date,coefficient=0.3 WHERE courier_id=driver;
    CALL courier_salary();
    ASSERT (SELECT coefficient=0.3 FROM courier WHERE courier_id=driver);
    ASSERT (SELECT amount=9118.20 FROM courier_pay WHERE courier_id=driver);
END $$;
DO $$
DECLARE
    oid uuid; cid uuid; pid uuid; other_id uuid;
BEGIN
    SELECT order_id,client_id INTO oid,cid FROM "order" LIMIT 1;
    SELECT product_id INTO pid FROM product LIMIT 1;
    INSERT INTO address(street,house_number) VALUES ('Центральная','1') RETURNING address_id INTO other_id;
    INSERT INTO restaurant(restaurant_name,address_id,description,work_start,work_end,inn,ogrn,bank_account,status)
    VALUES('Кафе',other_id,'Описание','08:00','20:00','1234567890','1234567890123','40702000000000000000','активен')
    RETURNING restaurant_id INTO other_id;
    BEGIN
        UPDATE product SET restaurant_id=other_id WHERE product_id=pid;
        ASSERT false;
    EXCEPTION WHEN raise_exception THEN ASSERT SQLERRM LIKE 'BR-7.3%'; END;
    BEGIN
        INSERT INTO review(client_id,order_id,entity_type,entity_id,description,rating)
        VALUES(cid,oid,'ресторан',other_id,'Ошибка',3);
        ASSERT false;
    EXCEPTION WHEN raise_exception THEN ASSERT SQLERRM LIKE 'BR-9.2%'; END;
    BEGIN
        UPDATE payment SET amount=1 WHERE order_id=oid;
        ASSERT false;
    EXCEPTION WHEN raise_exception THEN ASSERT SQLERRM LIKE 'BR-8.4%'; END;
    BEGIN
        DELETE FROM order_structure WHERE order_id=oid;
        ASSERT false;
    EXCEPTION WHEN raise_exception THEN ASSERT SQLERRM LIKE 'BR-7.10%'; END;
    BEGIN
        UPDATE order_structure SET quantity=1,unit_price=910 WHERE order_id=oid;
        ASSERT false;
    EXCEPTION WHEN check_violation THEN NULL; END;
    UPDATE product SET price=300 WHERE product_id=pid;
    UPDATE order_structure SET product_id=pid WHERE order_id=oid;
    ASSERT (SELECT unit_price=1820 FROM order_structure WHERE order_id=oid);
END $$;
-- Генерация в режиме немедленной проверки на пустой схеме.
SET CONSTRAINTS ALL IMMEDIATE;
CALL erase_test_data();
CALL insert_test_data(1);
DO $$
BEGIN
    ASSERT (SELECT count(*) FROM "order") = 5;
    ASSERT (SELECT count(*) FROM payment) = 5;
END $$;
ROLLBACK;
SELECT 'OK' AS result;
