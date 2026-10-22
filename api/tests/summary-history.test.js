const test=require('node:test');const assert=require('node:assert/strict');const fs=require('node:fs');const path=require('node:path');const vm=require('node:vm');
require('dotenv').config();
test('explicitly published historical mappings survive inactive table/field statuses',{skip:process.env.ALLOW_LOCAL_MAPPING_TEST!=='true'},async()=>{
 assert.equal(process.env.DB_NAME,'loggernet_live_20261014','Run only against the local restored database');
 const {Client}=require('pg');const client=new Client({host:process.env.DB_HOST,port:process.env.DB_PORT,user:process.env.DB_USER,password:process.env.DB_PASSWORD,database:process.env.DB_NAME});await client.connect();
 const source=fs.readFileSync(path.join(__dirname,'../loggernet.js'),'utf8');
 try{await client.query('BEGIN');await client.query(`
 CREATE TEMP TABLE server_tables(table_id uuid PRIMARY KEY,status text) ON COMMIT DROP;
 CREATE TEMP TABLE server_table_fields(field_id uuid PRIMARY KEY,status text) ON COMMIT DROP;
 CREATE TEMP TABLE unified_mapping_table(field_id uuid,table_id uuid,display_server_name text,display_table_name text,display_field_name text,display_units text,latitude numeric,longitude numeric,aggregation_type text,multiplier numeric,include_in_summary boolean) ON COMMIT DROP;
 CREATE TEMP TABLE summary_table(id uuid,field_id uuid,display_server_name text,display_table_name text,display_field_name text,units text,latitude numeric,longitude numeric,aggregation_type text,multiplier numeric) ON COMMIT DROP;`);
 const configs=[['active','active',true],['inactive','active',true],['active','inactive',true],['inactive','inactive',true],['active','active',false]];
 for(let i=0;i<configs.length;i++){const [tableStatus,fieldStatus,included]=configs[i];const id=`00000000-0000-4000-8000-${String(i+1).padStart(12,'0')}`;await client.query('INSERT INTO server_tables VALUES ($1,$2)',[id,tableStatus]);await client.query('INSERT INTO server_table_fields VALUES ($1,$2)',[id,fieldStatus]);await client.query("INSERT INTO unified_mapping_table VALUES ($1,$1,'Historical site '||$2,'daily',$2,'degC',-33,19,'1440',1,$3)",[id,'field'+i,included]);}
 const context={pool:client,console:{log(){},error(){}},uuid_generate_v4(){}};
 const start=source.indexOf('const insertIntoSummaryTable = async () => {');const end=source.indexOf('\nconst deleteFromSummaryTable',start);vm.runInNewContext(source.slice(start,end)+'\nthis.rebuild=insertIntoSummaryTable;',context);await context.rebuild();
 assert.equal((await client.query('SELECT count(*)::int AS n FROM summary_table')).rows[0].n,4,'Rebuild must include active, inactive-table, inactive-field and fully inactive mappings');
 const ds=source.indexOf("app.get('/api/unified_mapping_table/display_servers'");const de=source.indexOf('\napp.',ds+5);let displayHandler;vm.runInNewContext(source.slice(ds,de),{app:{get:(_path,handler)=>{displayHandler=handler;}},pool:client,setPublicCache(){},console});const response={json(body){this.body=body;},status(){return this;},send(message){throw new Error(message);}};await displayHandler({},response);assert.equal(response.body.length,4,'Public site selector must include inactive published sites');
 const rs=source.indexOf('async function reconcileSummaryTableFromUnified(client)');const re=source.indexOf("\napp.post('/api/unified_mapping_table/preflight'",rs);vm.runInNewContext(source.slice(rs,re)+'\nthis.reconcile=reconcileSummaryTableFromUnified;',context);
 await context.reconcile(client);assert.equal((await client.query('SELECT count(*)::int AS n FROM summary_table')).rows[0].n,4,'Reconcile must retain inactive published mappings');
 await client.query("UPDATE unified_mapping_table SET include_in_summary=false WHERE display_field_name='field3'");await context.reconcile(client);assert.equal((await client.query('SELECT count(*)::int AS n FROM summary_table')).rows[0].n,3,'Explicit unpublish must remove the historical mapping');
 await client.query('TRUNCATE summary_table');await client.query("UPDATE unified_mapping_table SET display_field_name=' ' WHERE display_field_name='field2'");await context.rebuild();assert.equal((await client.query('SELECT count(*)::int AS n FROM summary_table')).rows[0].n,2,'Blank display names must stay excluded');
 }finally{await client.query('ROLLBACK');await client.end();}
});
