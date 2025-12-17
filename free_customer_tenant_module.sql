-- Free Customer and Tenant Registration Module Script
SET DEFINE OFF;
SET LINESIZE 160;
SET PAGESIZE 100;

-- =========================================================
-- Helper Objects: Sequence, Views, Indexes
-- =========================================================

-- Sequence for registration audit (extra-effort item)
CREATE SEQUENCE seq_registration_audit
  START WITH 1
  INCREMENT BY 1
  NOCACHE;

-- Optional table for audit (create if not yet exists)
-- Comment out if you already created something similar
CREATE TABLE registration_audit (
  audit_id    NUMBER PRIMARY KEY,
  actor_type  VARCHAR2(20),
  created_at  TIMESTAMP,
  details     VARCHAR2(4000)
);

-- Views (used by queries and reports)
CREATE OR REPLACE VIEW v_active_contracts AS
SELECT c.contractid,
       c.tenantid,
       t.tenantname,
       s.shopname,
       s.stationid,
       st.stationname,
       c.contractstartdate,
       c.contractenddate,
       c.monthlyrental,
       c.contractstatus
FROM contract c
JOIN tenant t     ON t.tenantid = c.tenantid
JOIN shoplet s    ON s.shopletid = c.shopletid
JOIN station st   ON st.stationid = s.stationid
WHERE c.contractstatus = 'Active';

CREATE OR REPLACE VIEW v_ads_booking_summary AS
SELECT ab.adsbookingid,
       ab.customerid,
       c.companyname,
       aspc.spacelocation,
       st.stationname,
       ab.startdate,
       ab.enddate,
       p.amount,
       p.paymentstatus,
       aspc.stationid
FROM adsbooking ab
JOIN customer c     ON c.customerid = ab.customerid
JOIN adsspace aspc  ON aspc.adsspaceid = ab.adsspaceid
JOIN station st     ON st.stationid = aspc.stationid
JOIN payment p      ON p.paymentid = ab.paymentid;

-- Indexes (extra-effort items)
CREATE INDEX idx_contract_shoplet_status
  ON contract (shopletid, contractstatus);

CREATE INDEX idx_adsbooking_customer_date
  ON adsbooking (customerid, startdate);


-- =========================================================
-- Management Queries (multi-table; run manually as needed)
-- =========================================================

-- Q1 (Tactical): Tenant revenue by station with active contracts
COLUMN stationname FORMAT A20;
COLUMN total_rental FORMAT 999,999.99;
SELECT st.stationname,
       COUNT(DISTINCT c.contractid) AS active_contracts,
       SUM(c.monthlyrental)        AS total_rental
FROM v_active_contracts c
JOIN station st ON st.stationid = c.stationid
GROUP BY st.stationname
HAVING SUM(c.monthlyrental) > 0
ORDER BY total_rental DESC;

-- Q2 (Operational/Strategic): Ads customer spend by station and payment status
COLUMN status FORMAT A12;
COLUMN total_spend FORMAT 999,999.99;
SELECT st.stationname,
       p.paymentstatus AS status,
       COUNT(*)        AS bookings,
       SUM(p.amount)   AS total_spend
FROM v_ads_booking_summary v
JOIN station st ON st.stationid = v.stationid
JOIN payment p ON p.paymentid = v.paymentid
GROUP BY st.stationname, p.paymentstatus
ORDER BY total_spend DESC;


-- =========================================================
-- Stored Procedures (2)
-- =========================================================

-- P1: Register a customer (free) with validation and audit
CREATE OR REPLACE PROCEDURE register_customer(
    p_name    IN customer.customername%TYPE,
    p_company IN customer.companyname%TYPE,
    p_phone   IN customer.phonenumber%TYPE,
    p_email   IN customer.email%TYPE
) AS
    e_missing EXCEPTION; -- custom exception
BEGIN
    IF p_name IS NULL OR p_company IS NULL OR p_phone IS NULL OR p_email IS NULL THEN
        RAISE e_missing;
    END IF;

    INSERT INTO customer(customerid, customername, companyname, phonenumber, email, registrationdate)
    VALUES (NULL, p_name, p_company, p_phone, p_email, SYSDATE);

    INSERT INTO registration_audit(audit_id, actor_type, created_at, details)
    VALUES (seq_registration_audit.NEXTVAL, 'CUSTOMER', SYSTIMESTAMP,
            'Registered ' || p_name || ' (' || p_email || ')');

EXCEPTION
    WHEN e_missing THEN
        RAISE_APPLICATION_ERROR(-20001, 'All customer fields are required');
    WHEN DUP_VAL_ON_INDEX THEN
        RAISE_APPLICATION_ERROR(-20002, 'Email/phone already registered');
END;
/

-- P2: Create tenant + contract atomically
CREATE OR REPLACE PROCEDURE create_tenant_contract(
    p_tenant_name  IN tenant.tenantname%TYPE,
    p_phone        IN tenant.phonenumber%TYPE,
    p_email        IN tenant.email%TYPE,
    p_shoplet_id   IN contract.shopletid%TYPE,
    p_start_date   IN DATE,
    p_monthly_rent IN contract.monthlyrental%TYPE
) AS
BEGIN
    INSERT INTO tenant(tenantid, tenantname, phonenumber, email, startdate)
    VALUES (NULL, p_tenant_name, p_phone, p_email, NVL(p_start_date, SYSDATE));

    INSERT INTO contract(contractid,
                         contractstartdate,
                         monthlyrental,
                         tenantid,
                         shopletid,
                         paymentid,
                         contractstatus)
    VALUES (NULL,
            p_start_date,
            p_monthly_rent,
            (SELECT MAX(tenantid) FROM tenant),
            p_shoplet_id,
            NULL,
            'Active');

EXCEPTION
    WHEN OTHERS THEN
        RAISE_APPLICATION_ERROR(-20010,
          'Create tenant/contract failed: ' || SQLERRM);
END;
/


-- =========================================================
-- Triggers (2) – Business Rules
-- =========================================================

-- T1: Prevent overlapping contracts for same shoplet; update shoplet availability
CREATE OR REPLACE TRIGGER trg_contract_overlap
BEFORE INSERT OR UPDATE ON contract
FOR EACH ROW
DECLARE
    v_cnt NUMBER;
BEGIN
    SELECT COUNT(*) INTO v_cnt
    FROM contract c
    WHERE c.shopletid = :NEW.shopletid
      AND c.contractstatus = 'Active'
      AND c.contractid != NVL(:NEW.contractid, c.contractid)
      AND :NEW.contractstartdate < c.contractenddate
      AND :NEW.contractenddate   > c.contractstartdate;

    IF v_cnt > 0 THEN
        RAISE_APPLICATION_ERROR(-20020,
          'Overlapping active contract for this shoplet');
    END IF;

    IF :NEW.contractstatus = 'Active' THEN
        UPDATE shoplet
        SET availabilitystatus = 'Occupied'
        WHERE shopletid = :NEW.shopletid;
    ELSE
        UPDATE shoplet
        SET availabilitystatus = 'Vacant'
        WHERE shopletid = :NEW.shopletid;
    END IF;
END;
/

-- T2: Auto-set contract end date and deposit on INSERT
CREATE OR REPLACE TRIGGER trg_contract_defaults
BEFORE INSERT ON contract
FOR EACH ROW
BEGIN
    IF :NEW.contractstartdate IS NOT NULL THEN
        :NEW.contractenddate := ADD_MONTHS(:NEW.contractstartdate, 12);
    END IF;

    IF :NEW.monthlyrental IS NOT NULL THEN
        :NEW.depositamount := :NEW.monthlyrental * 2;
    END IF;
END;
/


-- =========================================================
-- Report Procedures (2) – use DBMS_OUTPUT
-- =========================================================

-- R1: Detail report of active contracts by station (single cursor)
CREATE OR REPLACE PROCEDURE rpt_active_contracts IS
    CURSOR c_contracts IS
        SELECT stationname,
               tenantname,
               shopname,
               contractstartdate,
               contractenddate,
               monthlyrental
        FROM v_active_contracts
        ORDER BY stationname, tenantname;
BEGIN
    DBMS_OUTPUT.PUT_LINE(
        RPAD('Station',20)||
        RPAD('Tenant',20)||
        RPAD('Shop',15)||
        'Start       End         Rental'
    );

    FOR r IN c_contracts LOOP
        DBMS_OUTPUT.PUT_LINE(
            RPAD(r.stationname,20)||
            RPAD(r.tenantname,20)||
            RPAD(r.shopname,15)||
            TO_CHAR(r.contractstartdate,'DD-MON-YYYY')||' '||
            TO_CHAR(r.contractenddate,'DD-MON-YYYY')||' '||
            TO_CHAR(r.monthlyrental,'999,999.99')
        );
    END LOOP;
END;
/

-- R2: Ads booking spend by station with nested cursor
CREATE OR REPLACE PROCEDURE rpt_ads_spend_by_station IS
    CURSOR c_station IS
        SELECT DISTINCT stationid, stationname
        FROM station st
        WHERE EXISTS (
          SELECT 1
          FROM v_ads_booking_summary v
          WHERE v.stationid = st.stationid
        );

    CURSOR c_bookings(p_station_id station.stationid%TYPE) IS
        SELECT customerid,
               companyname,
               startdate,
               enddate,
               amount,
               paymentstatus
        FROM v_ads_booking_summary
        WHERE stationid = p_station_id
        ORDER BY startdate;

    v_total NUMBER := 0;
BEGIN
    FOR s IN c_station LOOP
        v_total := 0;
        DBMS_OUTPUT.PUT_LINE('Station: ' || s.stationname);

        FOR b IN c_bookings(s.stationid) LOOP
            v_total := v_total + b.amount;
            DBMS_OUTPUT.PUT_LINE(
                '  ' || b.companyname || ' | ' ||
                TO_CHAR(b.startdate,'DD-MON') || ' to ' ||
                TO_CHAR(b.enddate,'DD-MON') || ' | ' ||
                b.paymentstatus || ' | ' ||
                TO_CHAR(b.amount,'999,999.99')
            );
        END LOOP;

        DBMS_OUTPUT.PUT_LINE(
          '  Station total: ' || TO_CHAR(v_total,'999,999.99')
        );
        DBMS_OUTPUT.PUT_LINE(
          '--------------------------------------------------'
        );
    END LOOP;
END;
/

-- End of Free Customer & Tenant Registration Module Script


