use crate::{
    domain,
    error::{ApiError, Result},
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{collections::HashSet, sync::OnceLock};
#[derive(Deserialize)]
pub struct Catalogue {
    pub routes: Vec<Route>,
    pub schemas: Value,
    pub fields: Value,
}
#[derive(Deserialize, Clone)]
pub struct Route {
    pub method: String,
    pub path: String,
    pub id: String,
    pub auth: String,
    pub status: u16,
    pub revision: bool,
    pub idempotency: bool,
    pub body: Value,
    pub query: Vec<Parameter>,
}
#[derive(Deserialize, Clone)]
pub struct Parameter {
    pub name: String,
    pub required: bool,
    pub schema: Value,
}
pub fn catalogue() -> &'static Catalogue {
    static C: OnceLock<Catalogue> = OnceLock::new();
    C.get_or_init(|| {
        serde_json::from_str(include_str!("contract.json")).expect("embedded API catalogue")
    })
}
fn resolve(schema: &Value) -> &Value {
    if let Some(r) = schema["$ref"].as_str() {
        return resolve(&catalogue().schemas[r.rsplit('/').next().unwrap()]);
    }
    if let Some(v) = schema["allOf"].as_array().and_then(|v| v.first()) {
        return resolve(v);
    }
    schema
}
pub fn validate(v: &Value, schema: &Value, depth: usize) -> Result<()> {
    if depth > 40 {
        return Err(ApiError::invalid());
    }
    let schema = resolve(schema);
    if let Some(options) = schema["anyOf"].as_array() {
        if options.iter().any(|s| validate(v, s, depth + 1).is_ok()) {
            return Ok(());
        }
        return Err(ApiError::invalid());
    }
    let kind = schema["type"].as_str().unwrap_or("");
    if v.is_null() {
        if kind == "null" {
            return Ok(());
        }
        return Err(ApiError::invalid());
    }
    match kind {
        "object" => {
            let object = v.as_object().ok_or_else(ApiError::invalid)?;

            if object.len() > 256 {
                return Err(ApiError::invalid());
            }
            for (k, v) in object {
                if let Some(s) = schema["properties"].get(k) {
                    validate(v, s, depth + 1)?;
                } else if let Some(additional) = schema.get("additionalProperties") {
                    if additional == false {
                        return Err(ApiError::invalid());
                    }
                    if additional.is_object() {
                        validate(v, additional, depth + 1)?;
                    }
                } else {
                    return Err(ApiError::invalid());
                }
            }
        }
        "array" => {
            for v in v.as_array().ok_or_else(ApiError::invalid)? {
                validate(v, &schema["items"], depth + 1)?;
            }
        }
        "string" => {
            let text = v.as_str().ok_or_else(ApiError::invalid)?;

            if schema["format"] == "date-time" {
                chrono::DateTime::parse_from_rfc3339(text).map_err(|_| ApiError::invalid())?;
            }
        }
        "integer" => {
            if v.as_i64().is_none() {
                return Err(ApiError::invalid());
            }
        }
        "boolean" if !v.is_boolean() => return Err(ApiError::invalid()),
        _ => {}
    }
    Ok(())
}
pub fn normalize(v: &Value, kind: &str) -> Value {
    if let Some(inner) = kind.strip_prefix('*') {
        if v.is_null() {
            return Value::Null;
        }
        return normalize(v, inner);
    }
    if let Some(inner) = kind.strip_prefix("[]") {
        if v.is_null() {
            return Value::Null;
        }
        return json!(
            v.as_array()
                .unwrap()
                .iter()
                .map(|v| normalize(v, inner))
                .collect::<Vec<_>>()
        );
    }
    if let Some(inner) = kind.strip_prefix("map[string]") {
        if v.is_null() {
            return Value::Null;
        }
        let mut keys = v.as_object().unwrap().keys().collect::<Vec<_>>();
        keys.sort();
        let mut out = json!({});
        for key in keys {
            out[key] = normalize(&v[key], inner);
        }
        return out;
    }
    if let Some(fields) = catalogue().fields.get(kind).and_then(Value::as_array) {
        let mut out = json!({});
        for f in fields {
            let key = f["name"].as_str().unwrap();
            let kind = f["kind"].as_str().unwrap();
            let value = normalize(&v[key], kind);
            if f["omit"] == true
                && (value.is_null()
                    || !kind.starts_with('*')
                        && (value == false
                            || value == 0
                            || value == ""
                            || value.as_array().is_some_and(Vec::is_empty)
                            || value.as_object().is_some_and(serde_json::Map::is_empty)))
            {
                continue;
            }
            out[key] = value;
        }
        return out;
    }
    if !v.is_null() {
        if kind == "time.Time" {
            return json!(go_time(
                chrono::DateTime::parse_from_rfc3339(v.as_str().unwrap())
                    .unwrap()
                    .to_rfc3339_opts(chrono::SecondsFormat::AutoSi, true)
            ));
        }
        return v.clone();
    }
    match kind {
        "string" => json!(""),
        "bool" => json!(false),
        "int" | "int64" => json!(0),
        "time.Time" => json!("0001-01-01T00:00:00Z"),
        _ => Value::Null,
    }
}
pub fn body_kind(schema: &Value) -> Option<&str> {
    schema["$ref"].as_str().and_then(|s| s.rsplit('/').next())
}
fn go_time(mut text: String) -> String {
    if text.as_bytes().get(19) == Some(&b'.') {
        let end = 20 + text[20..].find(['Z', '+', '-']).unwrap();
        let last = text[20..end].trim_end_matches('0').len() + 20;
        text.replace_range(if last == 20 { 19 } else { last }..end, "");
    }
    text
}
// Reject duplicate JSON keys before they can be overwritten by serde_json::Value.
struct Strict(Value);
impl<'de> Deserialize<'de> for Strict {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        struct V;
        impl<'de> serde::de::Visitor<'de> for V {
            type Value = Strict;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                write!(f, "JSON without duplicate keys")
            }
            fn visit_bool<E: serde::de::Error>(self, v: bool) -> std::result::Result<Strict, E> {
                Ok(Strict(json!(v)))
            }
            fn visit_i64<E: serde::de::Error>(self, v: i64) -> std::result::Result<Strict, E> {
                Ok(Strict(json!(v)))
            }
            fn visit_u64<E: serde::de::Error>(self, v: u64) -> std::result::Result<Strict, E> {
                Ok(Strict(json!(v)))
            }
            fn visit_f64<E: serde::de::Error>(self, v: f64) -> std::result::Result<Strict, E> {
                Ok(Strict(json!(v)))
            }
            fn visit_str<E: serde::de::Error>(self, v: &str) -> std::result::Result<Strict, E> {
                Ok(Strict(json!(v)))
            }
            fn visit_string<E: serde::de::Error>(
                self,
                v: String,
            ) -> std::result::Result<Strict, E> {
                Ok(Strict(json!(v)))
            }
            fn visit_unit<E: serde::de::Error>(self) -> std::result::Result<Strict, E> {
                Ok(Strict(Value::Null))
            }
            fn visit_none<E: serde::de::Error>(self) -> std::result::Result<Strict, E> {
                Ok(Strict(Value::Null))
            }
            fn visit_seq<A: serde::de::SeqAccess<'de>>(
                self,
                mut a: A,
            ) -> std::result::Result<Strict, A::Error> {
                let mut v = vec![];
                while let Some(Strict(item)) = a.next_element()? {
                    v.push(item);
                }
                Ok(Strict(json!(v)))
            }
            fn visit_map<A: serde::de::MapAccess<'de>>(
                self,
                mut a: A,
            ) -> std::result::Result<Strict, A::Error> {
                let mut v = json!({});
                let mut seen = HashSet::new();
                while let Some(key) = a.next_key::<String>()? {
                    if !seen.insert(key.clone()) || seen.len() > 256 {
                        return Err(serde::de::Error::custom("duplicate or excessive JSON keys"));
                    }
                    let Strict(value) = a.next_value()?;

                    v[&key] = value;
                }
                Ok(Strict(v))
            }
        }
        d.deserialize_any(V)
    }
}
pub fn parse(bytes: &[u8]) -> Result<Value> {
    let Strict(v) = serde_json::from_slice(bytes).map_err(|_| ApiError::invalid())?;

    fn depth(v: &Value, d: usize) -> Result<()> {
        if d > 40 {
            return Err(ApiError::invalid());
        }
        match v {
            Value::Array(v) => {
                for v in v {
                    depth(v, d + 1)?
                }
            }
            Value::Object(v) => {
                for v in v.values() {
                    depth(v, d + 1)?
                }
            }
            _ => {}
        }
        Ok(())
    }
    depth(&v, 0)?;

    Ok(v)
}
pub fn validate_query(
    route: &Route,
    uri: &axum::http::Uri,
) -> Result<std::collections::HashMap<String, String>> {
    let mut out = std::collections::HashMap::new();
    for (k, v) in url::form_urlencoded::parse(uri.query().unwrap_or("").as_bytes()) {
        if out.insert(k.to_string(), v.to_string()).is_some() || v.len() > 4096 {
            return Err(ApiError::invalid());
        }
        let p = route
            .query
            .iter()
            .find(|p| p.name == k)
            .ok_or_else(ApiError::invalid)?;

        match p.schema["type"].as_str() {
            Some("integer") => {
                v.parse::<i64>().map_err(|_| ApiError::invalid())?;
            }
            Some("boolean") if !matches!(v.as_ref(), "true" | "false") => {
                return Err(ApiError::invalid());
            }
            _ => {}
        }
        if let Some(values) = p.schema["enum"].as_array()
            && !values.iter().any(|x| x.as_str() == Some(v.as_ref()))
        {
            return Err(ApiError::invalid());
        }
        match k.as_ref() {
            "limit" => {
                if !(1..=100).contains(&v.parse::<usize>().map_err(|_| ApiError::invalid())?) {
                    return Err(ApiError::invalid());
                }
            }
            "date" => {
                let d = chrono::NaiveDate::parse_from_str(&v, "%Y-%m-%d")
                    .map_err(|_| ApiError::invalid())?;

                if d.format("%Y-%m-%d").to_string() != v {
                    return Err(ApiError::invalid());
                }
            }
            "start_time" => {
                if !(v == "now" && route.id == "library_slots") {
                    domain::hm(&v, false)?;
                }
            }
            "end_time" => {
                domain::hm(&v, true)?;
            }
            "account_id" | "building_id" | "room_id" | "reservation_id" | "task_id" => {
                if !domain::valid_id(&v) {
                    return Err(ApiError::invalid());
                }
            }
            "duration_minutes" => {
                if !(60..=360).contains(&v.parse::<i64>().unwrap_or(0)) {
                    return Err(ApiError::invalid());
                }
            }
            "floor" => {
                if !(-20..=200).contains(&v.parse::<i64>().unwrap_or(0)) {
                    return Err(ApiError::invalid());
                }
            }
            "run_from" | "run_until" => {
                chrono::DateTime::parse_from_rfc3339(&v).map_err(|_| ApiError::invalid())?;
            }
            _ => {}
        }
    }
    for p in &route.query {
        if p.required && out.get(&p.name).is_none_or(String::is_empty) {
            return Err(ApiError::invalid());
        }
    }
    if let (Some(a), Some(b)) = (out.get("run_from"), out.get("run_until"))
        && chrono::DateTime::parse_from_rfc3339(a).unwrap()
            > chrono::DateTime::parse_from_rfc3339(b).unwrap()
    {
        return Err(ApiError::invalid());
    }
    Ok(out)
}
