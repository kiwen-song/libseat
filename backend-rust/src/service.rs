type RefreshRow = (String, String, String, i64, Option<i64>, Option<i64>);
use crate::{
    crypto::{self, Cipher},
    database::{self, timestamp},
    domain::{self, b, n, s},
    error::{ApiError, Result},
    provider::{Provider, Session},
    runtime_config::Config,
    store::{self, Record, Store, id, now},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use rusqlite::{Connection, OptionalExtension, params};
use serde_json::{Value, json};
use std::{
    collections::HashSet,
    sync::{Arc, atomic::AtomicBool},
};
#[derive(Clone)]
pub struct Service {
    pub config: Arc<Config>,
    pub db: Store,
    pub provider: Provider,
    pub cipher: Arc<Cipher>,
    pub wake: Arc<tokio::sync::Notify>,
    pub ready: Arc<AtomicBool>,
}
#[derive(Clone, Default)]
pub struct Command {
    pub user: String,
    pub method: String,
    pub path: String,
    pub key: String,
    pub fingerprint: String,
}
impl Command {
    pub fn replay(&self, c: &Connection) -> Result<Option<(u16, Value)>> {
        if self.key.is_empty() {
            return Ok(None);
        }
        let row:Option<(String,String,String,u16,Option<String>,String)>=c.query_row("SELECT fingerprint,resource_kind,resource_id,response_status,response,state FROM idempotency_records WHERE user_id=? AND method=? AND path=? AND key=?",params![self.user,self.method,self.path,self.key],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?))).optional()?;

        let Some((fp, kind, rid, status, response, state)) = row else {
            return Ok(None);
        };
        if !crypto::equal(fp.as_bytes(), self.fingerprint.as_bytes()) {
            return Err(ApiError::new(
                409,
                "IDEMPOTENCY_CONFLICT",
                "同一幂等键对应不同请求",
            ));
        }
        if state == "pending" {
            return Err(ApiError::new(
                409,
                "COMMAND_IN_PROGRESS",
                "该命令正在处理，请稍后查询",
            ));
        }
        let data = if kind == "provider_accounts" {
            database::account(c, &self.user, &rid, false)?
        } else if !kind.is_empty() {
            Record::get(c, &kind, &rid, &self.user)?.data
        } else {
            serde_json::from_str(response.as_deref().unwrap_or("{}"))?
        };
        if status >= 400 {
            let mut e: ApiError = serde_json::from_value(data["error"].clone())?;

            e.status = status;
            return Err(e);
        }
        Ok(Some((status, data)))
    }
    pub fn save(
        &self,
        c: &Connection,
        kind: &str,
        rid: &str,
        status: u16,
        response: Option<&Value>,
        pending: bool,
    ) -> Result<()> {
        if self.key.is_empty() {
            return Ok(());
        }
        c.execute("INSERT INTO idempotency_records(user_id,method,path,key,fingerprint,resource_kind,resource_id,state,response_status,response,created_at,completed_at) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",params![self.user,self.method,self.path,self.key,self.fingerprint,kind,rid,if pending{"pending"}else{"complete"},status,response.map(Value::to_string),now(),if pending{None}else{Some(now())}])?;

        Ok(())
    }
    pub fn complete(
        &self,
        c: &Connection,
        kind: &str,
        rid: &str,
        status: u16,
        response: Option<&Value>,
    ) -> Result<()> {
        if self.key.is_empty() {
            return Ok(());
        }
        c.execute("UPDATE idempotency_records SET resource_kind=?,resource_id=?,state='complete',response_status=?,response=?,completed_at=? WHERE user_id=? AND method=? AND path=? AND key=? AND fingerprint=?",params![kind,rid,status,response.map(Value::to_string),now(),self.user,self.method,self.path,self.key,self.fingerprint])?;

        Ok(())
    }
}
#[derive(Clone, Debug)]
pub struct Account {
    pub id: String,
    pub user: String,
    pub provider: String,
    pub username: String,
    pub school_id: String,
    pub generation: i64,
    pub revision: i64,
    pub stored: bool,
    pub deleted: bool,
}
impl Account {
    pub fn get(c: &Connection, aid: &str, user: &str) -> Result<Self> {
        Ok(c.query_row("SELECT id,user_id,provider_id,school_username,school_user_id,generation,revision,credentials_stored,deleted FROM provider_accounts WHERE id=? AND (?='' OR user_id=?)",params![aid,user,user],|r|Ok(Self{id:r.get(0)?,user:r.get(1)?,provider:r.get(2)?,username:r.get(3)?,school_id:r.get(4)?,generation:r.get(5)?,revision:r.get(6)?,stored:r.get(7)?,deleted:r.get(8)?}))?)
    }
    pub fn identity(c: &Connection, provider: &str, username: &str) -> Result<Option<Self>> {
        let aid: Option<String> = c
            .query_row(
                "SELECT id FROM provider_accounts WHERE provider_id=? AND school_username=?",
                params![provider, username],
                |r| r.get(0),
            )
            .optional()?;

        aid.map(|id| Self::get(c, &id, "")).transpose()
    }
}
impl Service {
    pub fn new(config: Config) -> Result<Self> {
        let db = Store::open(&config.database, config.readers).map_err(|_| ApiError::internal())?;

        let provider = Provider::new(config.clone())?;

        let cipher = Arc::new(Cipher::new(config.keys.clone())?);
        Ok(Self {
            config: Arc::new(config),
            db,
            provider,
            cipher,
            wake: Arc::new(tokio::sync::Notify::new()),
            ready: Arc::new(AtomicBool::new(false)),
        })
    }
    pub fn capabilities(&self) -> Value {
        json!({"api_version":"v1","verification_modes":if self.provider.ocr_available(){vec!["manual","auto"]}else{vec!["manual"]},"notifications":{"in_app":true,"sse":true,"native_push":false},"limits":{"min_duration_minutes":60,"max_duration_minutes":360,"max_task_window_seconds":self.config.max_window.as_secs(),"max_targets":20,"max_captcha_count":3,"max_page_size":100},"event_types":event_types()})
    }
    pub fn provider_info(&self, p: &str) -> Result<Value> {
        if p != "lnu" {
            return Err(ApiError::not_found());
        }
        Ok(
            json!({"id":"lnu","name":"辽宁大学图书馆","capabilities":{"login_captcha":true,"booking_captcha":true,"reservation_actions":["check-in","leave","return","stop","cancel"]},"validation_scope":{"protocol":"Rust 原生学校协议实现，模拟学校测试验证","auto_login":"OCR 与学校原生登录协议","auto_booking":"原生持久化执行、租约与提交结果核对","multiword_captcha":"OCR 点选识别与人工验证码"}}),
        )
    }
    pub async fn account(&self, user: &str, aid: &str, allow_deleted: bool) -> Result<Account> {
        let (user, aid) = (user.to_owned(), aid.to_owned());
        let a = self
            .db
            .readers
            .run(move |c| Account::get(c, &aid, &user))
            .await?;

        if a.deleted && !allow_deleted {
            return Err(ApiError::not_found());
        }
        Ok(a)
    }
    pub async fn secret(&self, a: &Account, kind: &str) -> Result<String> {
        let (account, kind) = (a.id.clone(), kind.to_owned());
        let k = kind.clone();
        let(blob,nonce,encrypted):(String,Vec<u8>,Vec<u8>)=self.db.readers.run(move|c|c.query_row("SELECT key_id,nonce,ciphertext FROM encrypted_credentials WHERE account_id=? AND kind=?",params![account,kind],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).map_err(|e|if matches!(e,rusqlite::Error::QueryReturnedNoRows){ApiError::new(422,"CREDENTIAL_REQUIRED","缺少学校凭据")}else{e.into()})).await?;

        String::from_utf8(self.cipher.open(
            &blob,
            &nonce,
            &encrypted,
            &crypto::aad(&a.user, &a.id, &a.provider, &k),
        )?)
        .map_err(|_| ApiError::internal())
    }
    pub async fn check_session(&self, user: &str, aid: &str) -> Result<Value> {
        let a = self.account(user, aid, false).await?;
        let session = self.session(&a).await?;
        let status = match self.provider.user(&session).await {
            Ok(v) if s(&v, "id") == a.school_id && s(&v, "username") == a.username => "active",
            Ok(_) => {
                return Err(ApiError::new(
                    502,
                    "UPSTREAM_PROTOCOL_ERROR",
                    "学校会话身份不一致",
                ));
            }
            Err(e) if e.kind == "auth" => "expired",
            Err(e) => return Err(e),
        };
        let ocr = self.provider.ocr_available();
        self.db.write(move|c| {
            let current=Account::get(c,&a.id,&a.user)?;
            if current.deleted || current.generation != a.generation { return Err(store::conflict()); }
            let previous:String=c.query_row("SELECT session_status FROM provider_accounts WHERE id=?",[&a.id],|r|r.get(0))?;
            c.execute("UPDATE provider_accounts SET session_status=?,session_checked_at=?,revision=revision+1 WHERE id=? AND user_id=? AND generation=?",params![status,now(),a.id,a.user,a.generation])?;
            if status=="expired" && previous!="expired" {store::emit(c,&a.user,Some(&a.id),None,&a.id,"provider.session_expired",json!({"provider_account_id":a.id}))?;}
            database::account(c,&a.user,&a.id,ocr)
        }).await
    }
    pub async fn session(&self, a: &Account) -> Result<Session> {
        Ok(Session {
            token: self.secret(a, "token").await?,
            username: a.username.clone(),
            user_id: a.school_id.clone(),
            account: a.id.clone(),
            generation: a.generation,
        })
    }
    pub fn put_secret(&self, c: &Connection, a: &Account, kind: &str, plain: &str) -> Result<()> {
        let (nonce, ciphertext) = self.cipher.seal(
            &self.config.key_id,
            plain.as_bytes(),
            &crypto::aad(&a.user, &a.id, &a.provider, kind),
        )?;

        c.execute("INSERT INTO encrypted_credentials(account_id,kind,key_id,nonce,ciphertext,updated_at) VALUES(?,?,?,?,?,?) ON CONFLICT(account_id,kind) DO UPDATE SET key_id=excluded.key_id,nonce=excluded.nonce,ciphertext=excluded.ciphertext,updated_at=excluded.updated_at",params![a.id,kind,self.config.key_id,nonce,ciphertext,now()])?;

        Ok(())
    }
    fn seal_blob(&self, plain: &Value, user: &str, account: &str, kind: &str) -> Result<Value> {
        let (nonce, ciphertext) = self.cipher.seal(
            &self.config.key_id,
            &crypto::go_json(plain),
            &crypto::aad(user, account, "lnu", kind),
        )?;

        Ok(
            json!({"key_id":self.config.key_id,"nonce":STANDARD.encode(nonce),"ciphertext":STANDARD.encode(ciphertext)}),
        )
    }
    fn open_blob(&self, blob: &Value, user: &str, account: &str, kind: &str) -> Result<Value> {
        let nonce = STANDARD
            .decode(s(blob, "nonce"))
            .map_err(|_| ApiError::internal())?;

        let ciphertext = STANDARD
            .decode(s(blob, "ciphertext"))
            .map_err(|_| ApiError::internal())?;

        Ok(serde_json::from_slice(&self.cipher.open(
            s(blob, "key_id"),
            &nonce,
            &ciphertext,
            &crypto::aad(user, account, "lnu", kind),
        )?)?)
    }
    fn identity(&self, provider: &str, username: &str) -> String {
        crypto::fingerprint(
            &self.config.fingerprint_key,
            &crypto::go_json(&[provider, username]),
        )
    }
    pub async fn challenge(
        &self,
        aid: &str,
        proof: Option<&str>,
        user: Option<&str>,
    ) -> Result<Value> {
        let (id, proof, user) = (
            aid.to_owned(),
            proof.map(String::from),
            user.map(String::from),
        );
        self.db
            .readers
            .run(move |c| {
                let (data, hash, status, expiry, owner): (
                    String,
                    String,
                    String,
                    i64,
                    Option<String>,
                ) = c.query_row(
                    "SELECT data,proof_hash,status,expires_at,user_id FROM challenges WHERE id=?",
                    [&id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
                )?;

                if let Some(user) = user
                    && owner.as_deref() != Some(&user)
                {
                    return Err(ApiError::not_found());
                }
                if let Some(proof) = proof
                    && !crypto::equal(crypto::hash(&proof).as_bytes(), hash.as_bytes())
                {
                    return Err(ApiError::new(401, "UNAUTHENTICATED", "验证码证明无效"));
                }
                if expiry <= now() {
                    return Err(ApiError::new(410, "CHALLENGE_EXPIRED", "验证码已过期"));
                }
                if status != "active" {
                    return Err(ApiError::new(
                        409,
                        "CHALLENGE_STATE_CONFLICT",
                        "验证码状态已变化",
                    ));
                }
                let mut v: Value = serde_json::from_str(&data)?;

                v["server_time"] = json!(timestamp(now()));
                Ok(v)
            })
            .await
    }
    pub async fn create_login_challenge(
        &self,
        input: &Value,
        old: Option<(&str, &str)>,
    ) -> Result<Value> {
        let (mut username, mut cid, mut version) =
            (s(input, "school_username").trim().to_owned(), id("chl_"), 1);
        let identity;
        if let Some((old_id, proof)) = old {
            self.challenge(old_id, Some(proof), None).await?;

            let svc = self.clone();
            let old_id = old_id.to_owned();
            let proof = proof.to_owned();
            let tuple=self.db.write(move|c|{let(identity,secret,version):(String,String,i64)=c.query_row("SELECT identity,secret,version FROM challenges WHERE id=? AND proof_hash=? AND status='active' AND expires_at>?",params![old_id,crypto::hash(&proof),now()],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?)))?;


let secret=svc.open_blob(&serde_json::from_str(&secret)?,"",&identity,&format!("challenge:{old_id}"))?;

c.execute("UPDATE challenges SET status='busy' WHERE id=? AND version=?",params![old_id,version])?;

Ok((s(&secret,"username").to_owned(),old_id,version+1,identity))}).await?;

            (username, cid, version, identity) = tuple;
        } else {
            valid_credentials(s(input, "provider_id"), &username, "validation")?;

            identity = self.identity("lnu", &username);
        }
        let built = async {
            let cap = self.provider.login_captcha().await?;
            let (_, w, h) = crate::provider::image_bytes(s(&cap, "image"))?;

            let proof = crypto::token();
            let data = json!({"id":cid,"version":version,"type":"login","image":cap["image"],"hint_image":"","image_width":w,"image_height":h,"required_count":0,"expires_at":timestamp(now()+45000),"server_time":timestamp(now())});
            let secret = self.seal_blob(
                &json!({"username":username,"token":cap["token"]}),
                "",
                &identity,
                &format!("challenge:{cid}"),
            )?;
            Ok::<_, ApiError>((proof, data, secret))
        }
        .await;
        let (proof, data, secret) = match built {
            Ok(v) => v,
            Err(e) => {
                if let Some((old, _)) = old {
                    let old = old.to_owned();
                    let _ = self
                        .db
                        .write(move |c| {
                            c.execute(
                                "UPDATE challenges SET status='active' WHERE id=? AND status='busy' AND expires_at>?",
                                params![old, now()],
                            )?;
                            Ok(())
                        })
                        .await;
                }
                return Err(e);
            }
        };

        let saved = data.clone();
        let hash = crypto::hash(&proof);
        self.db.write(move|c|{if version==1{c.execute("INSERT INTO challenges(id,type,provider_id,identity,generation,plan_revision,version,status,proof_hash,expires_at,data,secret,created_at) VALUES(?,'login','lnu',?,0,0,1,'active',?,?,?,?,?)",params![cid,identity,hash,domain::time(&saved,"expires_at")?,saved.to_string(),secret.to_string(),now()])?;

}else if c.execute("UPDATE challenges SET version=?,status='active',proof_hash=?,expires_at=?,data=?,secret=? WHERE id=? AND version=? AND status='busy'",params![version,hash,domain::time(&saved,"expires_at")?,saved.to_string(),secret.to_string(),cid,version-1])?!=1{return Err(store::conflict());}Ok(())}).await?;

        let mut data = data;
        data["challenge_ticket"] = json!(proof);
        Ok(data)
    }
    async fn authenticate(
        &self,
        provider: &str,
        username: &str,
        password: &str,
        v: &Value,
    ) -> Result<(String, Value)> {
        let mode = s(v, "mode");
        let (cap, answer) = match mode {
            "auto" => {
                let mut cap = json!({});
                let mut answer = None;
                for _ in 0..3 {
                    cap = self.provider.login_captcha().await?;

                    match self.provider.solve(&cap, false).await {
                        Ok(v) => {
                            answer = Some(v.as_str().unwrap_or("").to_owned());
                            break;
                        }
                        Err(e) if e.code == "CAPTCHA_ABSTAINED" => {}
                        Err(e) => return Err(e),
                    }
                }
                (
                    cap,
                    answer.ok_or_else(|| {
                        ApiError::new(422, "CAPTCHA_ABSTAINED", "自动识别证据不足")
                    })?,
                )
            }
            "manual" => {
                let proof = s(v, "challenge_ticket").to_owned();
                let cid = s(v, "challenge_id").to_owned();
                let version = n(v, "challenge_version");
                let answer = s(v, "answer").to_owned();
                if cid.is_empty()
                    || version < 1
                    || proof.is_empty()
                    || answer.len() != 4
                    || !answer.bytes().all(|c| c.is_ascii_alphanumeric())
                {
                    return Err(ApiError::invalid());
                }
                let identity = self.identity(provider, username);
                let svc = self.clone();
                let cap=self.db.write(move|c|{let(secret,stored_version,status,expiry,hash,stored_identity,kind):(String,i64,String,i64,String,String,String)=c.query_row("SELECT secret,version,status,expires_at,proof_hash,identity,type FROM challenges WHERE id=?",[&cid],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?,r.get(6)?)))?;


if kind!="login"||stored_identity!=identity||!crypto::equal(crypto::hash(&proof).as_bytes(),hash.as_bytes()){return Err(ApiError::new(401,"UNAUTHENTICATED","验证码不属于该学校账号"));}
if stored_version!=version||status!="active"{return Err(ApiError::new(409,"CHALLENGE_STATE_CONFLICT","验证码状态已变化"));}
if expiry<=now(){return Err(ApiError::new(410,"CHALLENGE_EXPIRED","验证码已过期"));}
let secret=svc.open_blob(&serde_json::from_str(&secret)?,"",&identity,&format!("challenge:{cid}"))?;

c.execute("UPDATE challenges SET status='consumed' WHERE id=? AND version=?",params![cid,version])?;

Ok(secret)}).await?;

                (cap, answer)
            }
            "none" => {
                return Err(ApiError::new(
                    422,
                    "PROVIDER_CAPABILITY_UNSUPPORTED",
                    "学校登录需要验证码",
                ));
            }
            _ => return Err(ApiError::invalid()),
        };
        let token = self
            .provider
            .login(username, password, s(&cap, "token"), &answer)
            .await?;

        let info = self
            .provider
            .user(&Session {
                token: token.clone(),
                username: username.into(),
                ..Default::default()
            })
            .await?;

        if s(&info, "username") != username || s(&info, "id").is_empty() {
            return Err(ApiError::new(
                502,
                "UPSTREAM_PROTOCOL_ERROR",
                "学校登录身份不一致",
            ));
        }
        Ok((token, info))
    }
    pub async fn login(
        &self,
        input: Value,
        command: Option<Command>,
        account_id: Option<String>,
        lease: Option<store::Lease>,
        expected_revision: Option<i64>,
    ) -> Result<Value> {
        let provider = s(&input, "provider_id").to_owned();
        let username = s(&input, "school_username").trim().to_owned();
        let password = s(&input, "password").to_owned();
        valid_credentials(&provider, &username, &password)?;

        if command.is_none() && lease.is_none() {
            let device = &input["device"];
            if s(device, "installation_id").is_empty()
                || s(device, "installation_id").len() > 128
                || s(device, "name").len() > 80
                || !valid_platform(s(device, "platform"))
            {
                return Err(ApiError::invalid());
            }
        }
        let identity = self.identity(&provider, &username);
        let holder = id("login_");
        let user = command
            .as_ref()
            .map(|c| c.user.clone())
            .or_else(|| lease.as_ref().map(|l| l.user.clone()))
            .unwrap_or_default();
        let target = if let Some(aid) = &account_id {
            let a = self.account(&user, aid, false).await?;
            if a.provider != provider || a.username != username {
                return Err(store::conflict());
            }
            if let Some(rev) = expected_revision {
                store::revision(a.revision, rev)?;
            }
            Some(a)
        } else {
            None
        };
        let target2 = target.clone();
        let target_user = user.clone();
        let (cmd, identity2, holder2, provider2, username2, lease2, ttl) = (
            command.clone(),
            identity.clone(),
            holder.clone(),
            provider.clone(),
            username.clone(),
            lease.clone(),
            self.config.lease_ttl.as_millis() as i64,
        );
        self.db.write(move|c|{if let Some(cmd)=&cmd{if cmd.replay(c)?.is_some(){return Err(ApiError::new(409,"COMMAND_IN_PROGRESS","请读取幂等重放结果"));}cmd.save(c,"","",202,None,true)?;

}
if let Some(a)=&target2 {let current=Account::get(c,&a.id,&target_user)?;if current.deleted||current.generation!=a.generation{return Err(store::conflict());}
if let Some(rev)=expected_revision{store::revision(current.revision,rev)?;}}
c.execute("INSERT OR IGNORE INTO login_guards(identity) VALUES(?)",[&identity2])?;


let(active,next):(i64,i64)=c.query_row("SELECT active_until,next_attempt_at FROM login_guards WHERE identity=?",[&identity2],|r|Ok((r.get(0)?,r.get(1)?)))?;


if next>now(){let mut e=ApiError::new(429,"RATE_LIMITED","登录失败后需要等待");e.details=Some(Box::new(json!({"retry_after_seconds":((next-now()+999)/1000).max(1)})));return Err(e);}
if active>now(){return Err(store::busy());}
if let Some(l)=lease2{l.check(c)?;

}else if let Some(a)=Account::identity(c,&provider2,&username2)?{store::reserve(c,&a.id,"session",&holder2)?;

c.execute("UPDATE account_execution_leases SET owner=?,lease_until=?,generation=generation+1 WHERE account_id=? AND holder_id=?",params![holder2,now()+ttl,a.id,holder2])?;

}c.execute("UPDATE login_guards SET owner=?,active_until=? WHERE identity=?",params![holder2,now()+ttl,identity2])?;

Ok(())}).await?;

        let result = self
            .authenticate(&provider, &username, &password, &input["verification"])
            .await;
        let failed = result
            .as_ref()
            .err()
            .is_some_and(|e| e.kind == "auth" || e.code == "CAPTCHA_REJECTED");
        let result = match result {
            Ok((token, info)) => {
                let svc = self.clone();
                let target2 = target.clone();
                let (
                    identity2,
                    holder2,
                    user2,
                    provider2,
                    username2,
                    password2,
                    input2,
                    command2,
                    lease2,
                ) = (
                    identity.clone(),
                    holder.clone(),
                    user.clone(),
                    provider.clone(),
                    username.clone(),
                    password.clone(),
                    input.clone(),
                    command.clone(),
                    lease.clone(),
                );
                self.db.write(move|c|{let active:i64=c.query_row("SELECT count(*) FROM login_guards WHERE identity=? AND owner=? AND active_until>?",params![identity2,holder2,now()],|r|r.get(0))?;


if active!=1{return Err(store::busy());}
if let Some(a)=&target2 {let current=Account::get(c,&a.id,&a.user)?;if current.deleted||current.generation!=a.generation{return Err(store::conflict());}
if let Some(rev)=expected_revision{store::revision(current.revision,rev)?;}}
let mut a=if let Some(mut a)=Account::identity(c,&provider2,&username2)?{if !user2.is_empty()&&a.user!=user2{return Err(ApiError::new(409,"ACCOUNT_ALREADY_BOUND","学校账号已绑定其他用户"));}
if let Some(l)=&lease2{l.check(c)?;

}else{let count:i64=c.query_row("SELECT count(*) FROM account_execution_leases WHERE account_id=? AND holder_id=? AND lease_until>?",params![a.id,holder2,now()],|r|r.get(0))?;


if count!=1{return Err(store::busy());}}a.generation+=1;a.revision+=1;a.stored|=b(&input2,"remember_credential"); if b(&input2,"clear_credential"){a.stored=false;} a.deleted=false;c.execute("UPDATE provider_accounts SET school_user_id=?,generation=?,revision=?,session_status='active',credentials_stored=?,session_checked_at=?,deleted=0 WHERE id=?",params![s(&info,"id"),a.generation,a.revision,a.stored,now(),a.id])?;

a}else{let uid=if user2.is_empty(){id("usr_")}else{user2};
if !c.query_row("SELECT EXISTS(SELECT 1 FROM users WHERE id=?)",[&uid],|r|r.get::<_,bool>(0))?{c.execute("INSERT INTO users VALUES(?,?,?,?,?)",params![uid,if s(&info,"name").is_empty(){"读者"}else{s(&info,"name")},svc.config.timezone,1,now()])?;

defaults(c,&uid,&svc.config.timezone)?;

}
let a=Account{id:id("acc_"),user:uid,provider:provider2.clone(),username:username2.clone(),school_id:s(&info,"id").into(),generation:1,revision:1,stored:b(&input2,"remember_credential"),deleted:false};c.execute("INSERT INTO provider_accounts(id,user_id,provider_id,school_username,school_user_id,generation,revision,session_status,credentials_stored,session_checked_at,created_at,deleted) VALUES(?,?,?,?,?,?,?,'active',?,?,?,0)",params![a.id,a.user,a.provider,a.username,a.school_id,1,1,a.stored,now(),now()])?;

a};a.school_id=s(&info,"id").into();svc.put_secret(c,&a,"token",&token)?;


if b(&input2,"remember_credential"){svc.put_secret(c,&a,"password",&password2)?;

}
if b(&input2,"clear_credential"){crate::commands::cancel_account(c,&a.user,&a.id)?;
c.execute("DELETE FROM encrypted_credentials WHERE account_id=? AND kind='password'",[&a.id])?;
} c.execute("UPDATE challenges SET status='expired' WHERE account_id=? AND generation<>? AND status IN ('active','busy')",params![a.id,a.generation])?;

store::emit(c,&a.user,Some(&a.id),None,&a.id,"provider.session_refreshed",json!({"provider_account_id":a.id}))?;


let account=database::account(c,&a.user,&a.id,svc.provider.ocr_available())?;


if let Some(cmd)=&command2{cmd.complete(c,"provider_accounts",&a.id,if cmd.path=="/api/v1/provider-accounts"{201}else{200},None)?;

return Ok(account);}
if lease2.is_some(){return Ok(account);}
let access=crypto::token();
let refresh=crypto::token();
let session=id("ses_");
let family=id("fam_");c.execute("INSERT INTO app_sessions(id,user_id,device_id,family_id,access_hash,access_expires_at,created_at,last_seen_at,expires_at) VALUES(?,?,?,?,?,?,?,?,?)",params![session,a.user,s(&input2["device"],"installation_id"),family,crypto::hash(&access),now()+svc.config.access_ttl.as_millis()as i64,now(),now(),now()+svc.config.refresh_ttl.as_millis()as i64])?;

c.execute("INSERT INTO refresh_tokens VALUES(?,?,?,?,NULL)",params![crypto::hash(&refresh),session,family,now()+svc.config.refresh_ttl.as_millis()as i64])?;

Ok(json!({"access_token":access,"refresh_token":refresh,"token_type":"Bearer","expires_in":svc.config.access_ttl.as_secs(),"refresh_expires_in":svc.config.refresh_ttl.as_secs(),"user":database::user(c,&a.user)?,"provider_account":account}))}).await
            }
            Err(e) => Err(e),
        };
        let succeeded = result.is_ok();
        let err = result.as_ref().err().cloned();
        let svc = self.clone();
        let _=self.db.write(move|c|{if let Some(a)=Account::identity(c,&provider,&username)?{store::release(c,&a.id,&holder)?;

}
if failed{let failures:i64=c.query_row("SELECT failures FROM login_guards WHERE identity=? AND owner=?",params![identity,holder],|r|r.get(0))?;

c.execute("UPDATE login_guards SET owner='',active_until=0,failures=?,next_attempt_at=? WHERE identity=? AND owner=?",params![failures+1,now()+(15+15*(failures+1)).min(120)*1000,identity,holder])?;

}else if succeeded{c.execute("UPDATE login_guards SET owner='',active_until=0,failures=0,next_attempt_at=0 WHERE identity=? AND owner=?",params![identity,holder])?;

}else{c.execute("UPDATE login_guards SET owner='',active_until=0 WHERE identity=? AND owner=?",params![identity,holder])?;

}
if let(Some(cmd),Some(e))=(command,err){cmd.complete(c,"","",e.status,Some(&json!({"error":e})))?;

}
let _=svc;
let _=account_id;Ok(())}).await;
        result
    }
    pub async fn refresh_account(
        &self,
        input: Value,
        command: Command,
        a: Account,
    ) -> Result<Value> {
        let account = a.id.clone();
        let owner = id("refresh_");
        let ttl = self.config.lease_ttl.as_millis() as i64;
        let lease=self.db.write(move|c| {
            let holder:Option<(String,String)>=c.query_row("SELECT holder_kind,holder_id FROM account_execution_leases l WHERE account_id=? AND EXISTS(SELECT 1 FROM school_operations o WHERE o.account_id=l.account_id AND o.status IN ('submitting','reconciling'))",[account],|r|Ok((r.get(0)?,r.get(1)?))).optional()?;
            match holder {None=>Ok(None),Some((kind,rid))=> {
                if !matches!(kind.as_str(),"tasks"|"booking_attempts"|"reservation_operations") {return Err(store::busy());}
                Ok(Some(store::Lease::claim(c,&kind,&rid,&owner,ttl)?))
            }}
        }).await?;
        let result = self
            .login(input, Some(command), Some(a.id), lease.clone(), None)
            .await;
        if let Some(l) = lease {
            let succeeded = result.is_ok();
            self.db
                .write(move |c| {
                    if succeeded {
                        l.check(c)?;
                        c.execute(
                            &format!(
                                "UPDATE {} SET next_at=? WHERE id=? AND fence=? AND lease_owner=?",
                                store::table(&l.kind)?
                            ),
                            params![now(), l.id, l.fence, l.owner],
                        )?;
                    }
                    l.yield_lease(c)
                })
                .await?;
            self.wake.notify_one();
        }
        result
    }
    pub async fn refresh(&self, input: &Value) -> Result<Value> {
        let old = s(input, "refresh_token").to_owned();
        if !(32..=256).contains(&old.len()) {
            return Err(ApiError::invalid());
        }
        let svc = self.clone();
        self.db.write(move|c|{let row:Option<RefreshRow>=c.query_row("SELECT s.user_id,s.id,r.family_id,r.expires_at,r.consumed_at,s.revoked_at FROM refresh_tokens r JOIN app_sessions s ON s.id=r.session_id WHERE r.token_hash=?",[crypto::hash(&old)],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?,r.get(4)?,r.get(5)?))).optional()?;


let Some((user,session,family,expiry,consumed,revoked))=row else{return Ok(Err(ApiError::expired()))};
if consumed.is_some(){c.execute("UPDATE app_sessions SET revoked_at=? WHERE family_id=?",params![now(),family])?;

return Ok(Err(ApiError::new(401,"REFRESH_TOKEN_REUSED","刷新凭据重复使用，已撤销设备会话")));}
if revoked.is_some()||expiry<=now(){return Ok(Err(ApiError::expired()));}
let access=crypto::token();
let refresh=crypto::token();c.execute("UPDATE refresh_tokens SET consumed_at=? WHERE token_hash=? AND consumed_at IS NULL",params![now(),crypto::hash(&old)])?;

c.execute("UPDATE app_sessions SET access_hash=?,access_expires_at=?,last_seen_at=?,expires_at=? WHERE id=? AND revoked_at IS NULL",params![crypto::hash(&access),now()+svc.config.access_ttl.as_millis()as i64,now(),now()+svc.config.refresh_ttl.as_millis()as i64,session])?;

c.execute("INSERT INTO refresh_tokens VALUES(?,?,?,?,NULL)",params![crypto::hash(&refresh),session,family,now()+svc.config.refresh_ttl.as_millis()as i64])?;


let accounts=database::accounts(c,&user,svc.provider.ocr_available())?;

Ok(Ok(json!({"access_token":access,"refresh_token":refresh,"token_type":"Bearer","expires_in":svc.config.access_ttl.as_secs(),"refresh_expires_in":svc.config.refresh_ttl.as_secs(),"user":database::user(c,&user)?,"provider_account":accounts.first().cloned().unwrap_or_else(||json!({"id":"","provider_id":"","school_username_masked":"","session_status":"","credentials_stored":false,"auto_login_available":false,"session_checked_at":null,"revision":0,"created_at":"0001-01-01T00:00:00Z","deleted":false}))}))) }).await?
    }
    pub async fn mutate(
        &self,
        cmd: Command,
        status: u16,
        f: impl FnOnce(&Connection) -> Result<Record> + Send + 'static,
    ) -> Result<Value> {
        let out = self
            .db
            .write(move |c| {
                if let Some((_, data)) = cmd.replay(c)? {
                    return Ok(data);
                }
                let r = f(c)?;

                cmd.save(c, &r.kind, &r.id, status, None, false)?;

                Ok(r.data)
            })
            .await?;

        self.wake.notify_one();
        Ok(out)
    }
    pub async fn plain(
        &self,
        cmd: Command,
        f: impl FnOnce(&Connection) -> Result<Value> + Send + 'static,
    ) -> Result<Value> {
        let out = self
            .db
            .write(move |c| {
                if let Some((_, data)) = cmd.replay(c)? {
                    return Ok(data);
                }
                let out = f(c)?;

                cmd.save(c, "", "", 200, Some(&out), false)?;

                Ok(out)
            })
            .await?;

        self.wake.notify_one();
        Ok(out)
    }
    pub async fn plan(
        &self,
        user: &str,
        input: Value,
        old: Option<(String, i64)>,
    ) -> Result<Value> {
        let aid = s(&input, "provider_account_id");
        let a = self.account(user, aid, false).await?;

        let session = self.session(&a).await?;

        let mut planned = crate::planner::plan(&self.provider, &session, input).await?;

        planned.data["id"] = json!(
            old.as_ref()
                .map(|v| v.0.clone())
                .unwrap_or_else(|| id("pln_"))
        );
        let user = user.to_owned();
        self.db.write(move|c|{let mut r=if let Some((rid,rev))=old{let mut r=Record::get(c,"booking_plans",&rid,&user)?;

store::revision(r.revision,rev)?;


let active:i64=c.query_row("SELECT count(*) FROM booking_attempts WHERE parent_id=? AND status NOT IN ('succeeded','failed','cancelled','expired')",[&rid],|r|r.get(0))?;


if active>0{return Err(store::conflict());}r.data=planned.data;r.private=planned.private;r.generation=a.generation;r.update(c)?;

r}else{let mut r=Record::new("booking_plans",&user,Some(a.id),"active",planned.data);r.private=planned.private;r.generation=a.generation;r.insert(c)?;

r};r.data["expired"]=json!(false);Ok(r.data)}).await
    }
    pub async fn make_booking_challenge(
        &self,
        a: &Account,
        session: &Session,
        attempt: &Record,
    ) -> Result<Value> {
        let cap = self.provider.booking_captcha(session).await?;

        let (_, w, h) = crate::provider::image_bytes(s(&cap, "image"))?;

        crate::provider::image_bytes(s(&cap, "hint_image"))?;

        let cid = id("chl_");
        let data = json!({"id":cid,"version":n(&attempt.data,"captcha_refreshes")+1,"type":"booking","image":cap["image"],"hint_image":cap["hint_image"],"image_width":w,"image_height":h,"required_count":cap["required_count"],"expires_at":timestamp(now()+45000),"server_time":timestamp(now())});
        let secret = self.seal_blob(
            &json!({"username":a.username,"token":cap["token"]}),
            &a.user,
            &a.id,
            &format!("challenge:{cid}"),
        )?;

        Ok(json!({"data":data,"secret":secret}))
    }
    pub fn insert_booking_challenge(
        &self,
        c: &Connection,
        a: &Account,
        attempt: &mut Record,
        ch: &Value,
    ) -> Result<()> {
        let data = &ch["data"];
        c.execute("UPDATE challenges SET status='consumed' WHERE attempt_id=? AND status IN ('active','busy')",[&attempt.id])?;

        c.execute("INSERT INTO challenges(id,type,provider_id,identity,user_id,account_id,attempt_id,generation,plan_revision,version,status,proof_hash,expires_at,data,secret,created_at) VALUES(?,'booking','lnu',?,?,?,?,?,?,?,'active','',?,?,?,?)",params![s(data,"id"),self.identity(&a.provider,&a.username),a.user,a.id,attempt.id,attempt.generation,n(&attempt.data,"plan_revision"),n(data,"version"),domain::time(data,"expires_at")?,data.to_string(),ch["secret"].to_string(),now()])?;

        attempt.data["challenge_id"] = data["id"].clone();
        attempt.data["captcha_refreshes"] = json!(n(&attempt.data, "captcha_refreshes") + 1);
        attempt.private["challenge_id"] = data["id"].clone();
        attempt.private["challenge_version"] = data["version"].clone();
        attempt.private["clicks"] = json!([]);
        attempt.private["checking_started"] = json!(false);
        Ok(())
    }
    pub async fn challenge_token(&self, a: &Account, cid: &str) -> Result<String> {
        let cid = cid.to_owned();
        let cid2 = cid.clone();
        let blob = self
            .db
            .readers
            .run(move |c| {
                let blob: String =
                    c.query_row("SELECT secret FROM challenges WHERE id=?", [cid], |r| {
                        r.get(0)
                    })?;

                Ok(serde_json::from_str::<Value>(&blob)?)
            })
            .await?;

        Ok(s(
            &self.open_blob(&blob, &a.user, &a.id, &format!("challenge:{cid2}"))?,
            "token",
        )
        .to_owned())
    }
    pub fn upsert_reservation(&self, c: &Connection, a: &Account, mut v: Value) -> Result<Value> {
        let current = Account::get(c, &a.id, &a.user)?;

        if current.deleted || current.generation != a.generation {
            return Err(store::conflict());
        }
        let mut changed = true;
        let upstream = s(&v, "upstream_reservation_id").to_owned();
        let old: Option<String> = c
            .query_row(
                "SELECT id FROM reservations WHERE account_id=? AND upstream_id=?",
                params![a.id, upstream],
                |r| r.get(0),
            )
            .optional()?;

        let mut r = if let Some(rid) = old {
            let mut r = Record::get(c, "reservations", &rid, &a.user)?;

            changed = ["status", "start_time", "end_time"]
                .iter()
                .any(|k| v[*k] != r.data[*k]);
            for k in [
                "seat_id",
                "room_id",
                "building_id",
                "room_name",
                "building_name",
                "seat_name",
            ] {
                if s(&v, k).is_empty() {
                    v[k] = r.data[k].clone();
                }
            }
            v["id"] = json!(rid);
            v["created_at"] = r.data["created_at"].clone();
            r.status = s(&v, "status").into();
            r.data = v;
            r.generation = a.generation;
            r.update(c)?;

            r
        } else {
            v["id"] = json!(id("res_"));
            let mut r = Record::new(
                "reservations",
                &a.user,
                Some(a.id.clone()),
                s(&v, "status"),
                v.clone(),
            );
            r.upstream = Some(upstream);
            r.generation = a.generation;
            r.insert(c)?;

            r
        };
        if changed {
            store::emit(
                c,
                &a.user,
                Some(&a.id),
                None,
                &r.id,
                "reservation.updated",
                json!({"reservation_id":r.id,"status":r.status}),
            )?;
        }
        Ok(r.data.take())
    }
    pub async fn sync_reservations(
        &self,
        user: &str,
        aid: &str,
        history: bool,
    ) -> Result<Vec<Value>> {
        let a = self.account(user, aid, false).await?;

        let session = self.session(&a).await?;

        let mut values = self.provider.reservations(&session, None).await?;

        if history {
            let mut fingerprints = HashSet::new();
            let mut seen = values
                .iter()
                .map(|v| s(v, "upstream_reservation_id").to_owned())
                .collect::<HashSet<_>>();
            let mut complete = false;
            for page in 1..=100 {
                let rows = self
                    .provider
                    .reservations(&session, Some((page, 100)))
                    .await?;

                if !fingerprints.insert(crypto::hash(
                    &rows
                        .iter()
                        .map(|v| s(v, "upstream_reservation_id"))
                        .collect::<Vec<_>>()
                        .join("|"),
                )) {
                    complete = true;
                    break;
                }
                for v in &rows {
                    if seen.insert(s(v, "upstream_reservation_id").into()) {
                        values.push(v.clone());
                    }
                }
                if rows.len() < 100 {
                    complete = true;
                    break;
                }
            }
            if !complete {
                return Err(ApiError::new(
                    502,
                    "UPSTREAM_PROTOCOL_ERROR",
                    "学校历史分页超出预算",
                ));
            }
        }
        let svc = self.clone();
        self.db
            .write(move |c| {
                values
                    .into_iter()
                    .map(|v| svc.upsert_reservation(c, &a, v))
                    .collect()
            })
            .await
    }
    pub async fn recent(&self, session: &Session) -> Result<Vec<Value>> {
        let mut values = self.provider.reservations(session, None).await?;

        let mut seen = values
            .iter()
            .map(|v| s(v, "upstream_reservation_id").to_owned())
            .collect::<HashSet<_>>();
        for v in self.provider.reservations(session, Some((1, 100))).await? {
            if seen.insert(s(&v, "upstream_reservation_id").into()) {
                values.push(v);
            }
        }
        Ok(values)
    }
}
pub fn valid_platform(s: &str) -> bool {
    matches!(s, "ios" | "android" | "web" | "other")
}
pub fn valid_credentials(provider: &str, username: &str, password: &str) -> Result<()> {
    if provider != "lnu" {
        return Err(ApiError::not_found());
    }
    if username.is_empty()
        || username.len() > 128
        || password.is_empty()
        || password.len() > 256
        || username.chars().any(|c| c < '!' || c == '\u{7f}')
    {
        return Err(ApiError::invalid());
    }
    Ok(())
}
fn defaults(c: &Connection, user: &str, tz: &str) -> Result<()> {
    let p = json!({"revision":1,"providers":{"lnu":{"start_mode":"fixed","start_time":"08:00","duration_minutes":180,"targets":[{"building_id":"2","room_id":"29","seat_names":[]},{"building_id":"2","room_id":"30","seat_names":[]}],"fallback":{"allow_shorter":false,"min_duration_minutes":60,"allow_later_start":false}}}});
    let mut r = Record::new("preferences", user, None, "active", p);
    r.insert(c)?;

    let mut r = Record::new(
        "notification_preferences",
        user,
        None,
        "active",
        json!({"revision":1,"event_types":[],"quiet_start":null,"quiet_end":null,"timezone":tz}),
    );
    r.insert(c)?;

    Ok(())
}
pub fn task_value(input: &Value, schedule: Option<&str>) -> Value {
    json!({"id":id("tsk_"),"revision":1,"kind":input["kind"],"provider_account_id":input["provider_account_id"],"run_at":input["run_at"],"deadline_at":input["deadline_at"],"timezone":input["timezone"].as_str().unwrap_or(""),"arrangement_snapshot":input["arrangement"],"retry_policy":input["retry_policy"],"status":"scheduled","cancel_requested":false,"pause_requested":false,"attempt_count":0,"login_attempts":0,"last_error":null,"next_attempt_at":null,"booking_attempt_id":null,"reservation_id":null,"schedule_id":schedule,"client_reference":input["client_reference"].as_str().unwrap_or(""),"created_at":timestamp(now()),"updated_at":timestamp(now()),"result_message":""})
}
pub fn attempt_value(plan: &Record, mode: &str, task: Option<&str>, reference: &str) -> Value {
    json!({"id":id("bat_"),"plan_id":plan.id,"plan_revision":plan.revision,"plan_snapshot":plan.data,"verification_mode":mode,"status":"queued","reservation_id":null,"last_error":null,"challenge_id":null,"captcha_refreshes":0,"task_id":task,"client_reference":reference,"created_at":timestamp(now()),"updated_at":timestamp(now()),"next_attempt_at":null})
}
pub fn event_types() -> Vec<String> {
    serde_json::from_str(include_str!("event_types.json")).unwrap()
}
