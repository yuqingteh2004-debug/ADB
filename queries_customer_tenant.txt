-- Queries for Free Customer & Tenant Registration Module
SET DEFINE OFF;
SET LINESIZE 160;
SET PAGESIZE 100;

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


