// NON-DEPLOYABLE design proof only. Creates fresh local fixture tables.
// This file is intentionally excluded from the production migrations and default test script.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { PGlite } from '@electric-sql/pglite';

async function fixture(t){
 const db=new PGlite();t.after(()=>db.close());
 await db.exec(`
 CREATE TABLE fixture_catalogue(
   item_id text primary key, title text not null, variant text not null,
   content_version integer not null, operational_revision integer not null,
   price_paise integer not null, on_hand integer not null
 );
 CREATE TABLE fixture_order_line(
   order_id text not null, item_id text not null,
   quantity integer not null, price_paise integer not null,
   title_at_order text, variant_at_order text, content_version_at_order integer,
   operational_revision_at_order integer,
   primary key(order_id,item_id),
   check ((title_at_order is null AND variant_at_order is null AND content_version_at_order is null AND operational_revision_at_order is null)
     OR (title_at_order is not null AND variant_at_order is not null AND content_version_at_order is not null AND operational_revision_at_order is not null))
 );
 CREATE TABLE fixture_return(order_id text, item_id text, returned_units integer);
 CREATE TABLE fixture_statement(order_id text, item_id text, report_ref text, explicit_adjustment_paise integer);
 INSERT INTO fixture_catalogue VALUES ('pot','Handmade clay pot','Small, red',1,1,15025,5);
 `);
 return db;
}
async function row(db,sql,params=[]){return (await db.query(sql,params)).rows[0];}
async function acceptedFixtureQuote(db,q){
 // Small business-state proof, not a concurrent transaction/production quote handler.
 const prior=await row(db,'SELECT * FROM fixture_order_line WHERE order_id=$1 AND item_id=$2',[q.order_id,q.item_id]);
 if(prior){
   if(prior.quantity!==q.quantity||prior.price_paise!==q.price_paise||prior.content_version_at_order!==q.content_version)
     throw new Error('Fixture: quote differs from recorded order line');
   return prior;
 }
 const current=await row(db,'SELECT * FROM fixture_catalogue WHERE item_id=$1',[q.item_id]);
 if(!current||current.content_version!==q.content_version||current.price_paise!==q.price_paise)
   throw new Error('Fixture: quote content or price is stale');
 if(q.quantity<1) throw new Error('Fixture: invalid quantity');
 return row(db,`INSERT INTO fixture_order_line(order_id,item_id,quantity,price_paise,title_at_order,variant_at_order,content_version_at_order,operational_revision_at_order)
 VALUES($1,$2,$3,$4,$5,$6,$7,$8) RETURNING *`,
 [q.order_id,q.item_id,q.quantity,q.price_paise,current.title,current.variant,current.content_version,current.operational_revision]);
}
const oldQuote={order_id:'old',item_id:'pot',quantity:3,price_paise:15025,content_version:1};
const newQuote={order_id:'new',item_id:'pot',quantity:1,price_paise:17000,content_version:2};
const oldTitle='Handmade clay pot',newTitle='Painted clay planter';
async function simulateFutureContentEdit(db){
 // A hypothetical operation on a test table; current app does not provide name/variant edits.
 await db.exec("UPDATE fixture_catalogue SET title='Painted clay planter',variant='Large, blue',content_version=2,operational_revision=3,price_paise=17000 WHERE item_id='pot'");
}
async function displayLine(db,orderId){
 return row(db,`SELECT o.order_id,o.item_id,o.quantity,o.price_paise,
   coalesce(o.title_at_order,c.title,o.item_id) AS display_title,
   CASE WHEN o.title_at_order IS NOT NULL THEN 'ORDER_TIME' WHEN c.title IS NOT NULL THEN 'CURRENT_CATALOGUE_LABEL' ELSE 'ITEM_ID_ONLY' END AS label_source,
   o.variant_at_order, o.content_version_at_order,
   o.quantity*o.price_paise AS original_gross_paise
 FROM fixture_order_line o LEFT JOIN fixture_catalogue c ON c.item_id=o.item_id WHERE o.order_id=$1`,[orderId]);
}

test('fixture: old title, variant and version remain; new quote captures new version',async t=>{
 const db=await fixture(t);
 // Ordinary stock edit bumps the operational revision, not the hypothetical content version.
 await db.exec("UPDATE fixture_catalogue SET on_hand=7,operational_revision=2 WHERE item_id='pot'");
 const old=await acceptedFixtureQuote(db,oldQuote);assert.equal(old.title_at_order,oldTitle);assert.equal(old.variant_at_order,'Small, red');
 assert.equal(old.content_version_at_order,1);assert.equal(old.operational_revision_at_order,2);
 await simulateFutureContentEdit(db);
 const fresh=await acceptedFixtureQuote(db,newQuote);
 assert.equal(fresh.title_at_order,newTitle);assert.equal(fresh.variant_at_order,'Large, blue');assert.equal(fresh.content_version_at_order,2);
 assert.equal(fresh.operational_revision_at_order,3);
 assert.deepEqual(await row(db,"SELECT * FROM fixture_order_line WHERE order_id='old'"),old);
 assert.equal((await displayLine(db,'old')).original_gross_paise,45075);
 assert.equal((await displayLine(db,'new')).original_gross_paise,17000);
});
test('fixture: exact order-line repeat retains recorded snapshot; distinct stale quote cannot be replaced',async t=>{
 const db=await fixture(t);
 const old=await acceptedFixtureQuote(db,oldQuote);
 await simulateFutureContentEdit(db);
 assert.deepEqual(await acceptedFixtureQuote(db,oldQuote),old);
 await assert.rejects(acceptedFixtureQuote(db,{...oldQuote,content_version:2,price_paise:17000}),/differs from recorded/);
 await assert.rejects(acceptedFixtureQuote(db,{...oldQuote,quantity:2}),/differs from recorded/);
 await assert.rejects(acceptedFixtureQuote(db,{...oldQuote,order_id:'stale'}),/stale/);
 assert.equal((await row(db,'SELECT count(*)::integer AS count FROM fixture_order_line')).count,1);
});
test('fixture: return and statement display use original product identity and separate adjustment',async t=>{
 const db=await fixture(t);
 await acceptedFixtureQuote(db,oldQuote);
 await simulateFutureContentEdit(db);await acceptedFixtureQuote(db,newQuote);
 await db.exec("INSERT INTO fixture_return VALUES ('old','pot',1); INSERT INTO fixture_statement VALUES ('old','pot','fixture-report',-15025)");
 const old=await displayLine(db,'old');assert.equal(old.display_title,oldTitle);assert.equal(old.label_source,'ORDER_TIME');
 const returned=await row(db,`SELECT o.title_at_order,o.variant_at_order,o.content_version_at_order,r.returned_units,o.price_paise
 FROM fixture_return r JOIN fixture_order_line o ON o.order_id=r.order_id AND o.item_id=r.item_id WHERE r.order_id='old'`);
 assert.deepEqual(returned,{title_at_order:oldTitle,variant_at_order:'Small, red',content_version_at_order:1,returned_units:1,price_paise:15025});
 const statement=await row(db,`SELECT o.title_at_order,o.quantity*o.price_paise AS original_gross_paise,s.explicit_adjustment_paise,
 o.quantity*o.price_paise+s.explicit_adjustment_paise AS fixture_net_paise
 FROM fixture_statement s JOIN fixture_order_line o ON o.order_id=s.order_id AND o.item_id=s.item_id WHERE s.report_ref='fixture-report'`);
 assert.deepEqual(statement,{title_at_order:oldTitle,original_gross_paise:45075,explicit_adjustment_paise:-15025,fixture_net_paise:30050});
 assert.equal((await displayLine(db,'new')).display_title,newTitle);
});
test('fixture: legacy unknown title is labelled as current catalogue, not reconstructed history',async t=>{
 const db=await fixture(t);
 await db.exec("INSERT INTO fixture_order_line(order_id,item_id,quantity,price_paise) VALUES ('legacy','pot',2,12000),('missing','deleted-item',1,8000)");
 await simulateFutureContentEdit(db);
 const legacy=await displayLine(db,'legacy');
 assert.equal(legacy.display_title,newTitle);assert.equal(legacy.label_source,'CURRENT_CATALOGUE_LABEL');
 assert.equal(legacy.variant_at_order,null);assert.equal(legacy.content_version_at_order,null);
 assert.equal(legacy.original_gross_paise,24000);
 const missing=await displayLine(db,'missing');
 assert.equal(missing.display_title,'deleted-item');assert.equal(missing.label_source,'ITEM_ID_ONLY');
 assert.equal(missing.content_version_at_order,null);
});
