package httpapi

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"reflect"
	"strings"
	"unicode/utf8"

	"libseat/backend/internal/domain"
	"libseat/backend/internal/service"
)

func uniqueJSON(d *json.Decoder, depth int) error {
	if depth > 40 {
		return domain.Invalid("JSON 嵌套过深")
	}
	token, e := d.Token()
	if e != nil {
		return domain.Invalid("请求体须为有效 JSON 对象")
	}
	delim, ok := token.(json.Delim)
	if !ok {
		return nil
	}
	switch delim {
	case '{':
		seen := map[string]bool{}
		for d.More() {
			key, e := d.Token()
			if e != nil {
				return domain.Invalid("JSON 无效")
			}
			name, ok := key.(string)
			if !ok || seen[name] {
				return domain.Invalid("JSON 对象包含重复字段")
			}
			seen[name] = true
			if len(seen) > 256 {
				return domain.Invalid("JSON 字段过多")
			}
			if e = uniqueJSON(d, depth+1); e != nil {
				return e
			}
		}
	case '[':
		for d.More() {
			if e = uniqueJSON(d, depth+1); e != nil {
				return e
			}
		}
	default:
		return domain.Invalid("JSON 无效")
	}
	_, e = d.Token()
	if e != nil {
		return domain.Invalid("JSON 无效")
	}
	return nil
}
func strictFields(v any, t reflect.Type) error {
	if t.Kind() == reflect.Pointer {
		if v == nil {
			return nil
		}
		return strictFields(v, t.Elem())
	}
	if v == nil {
		return domain.Invalid("非空字段不能为 null")
	}
	if t == reflect.TypeOf(json.RawMessage{}) || t.PkgPath() == "time" {
		return nil
	}
	switch t.Kind() {
	case reflect.Struct:
		o, ok := v.(map[string]any)
		if !ok {
			return domain.Invalid("字段须为 JSON 对象")
		}
		fields := map[string]reflect.Type{}
		for i := 0; i < t.NumField(); i++ {
			f := t.Field(i)
			tag := strings.Split(f.Tag.Get("json"), ",")[0]
			if tag != "" && tag != "-" {
				fields[tag] = f.Type
			}
		}
		for key, value := range o {
			field, ok := fields[key]
			if !ok {
				return domain.Invalid("请求包含未知可写字段")
			}
			if e := strictFields(value, field); e != nil {
				return e
			}
		}
	case reflect.Slice, reflect.Array:
		values, ok := v.([]any)
		if !ok {
			return domain.Invalid("字段须为数组")
		}
		for _, value := range values {
			if e := strictFields(value, t.Elem()); e != nil {
				return e
			}
		}
	case reflect.Map:
		o, ok := v.(map[string]any)
		if !ok {
			return domain.Invalid("字段须为对象")
		}
		for _, value := range o {
			if e := strictFields(value, t.Elem()); e != nil {
				return e
			}
		}
	}
	return nil
}
func body(w http.ResponseWriter, r *http.Request, spec Route, max int64) (any, []byte, error) {
	data, e := io.ReadAll(http.MaxBytesReader(w, r.Body, max))
	if e != nil {
		var large *http.MaxBytesError
		if errors.As(e, &large) {
			return nil, nil, domain.Err(413, "REQUEST_TOO_LARGE", "请求体超过服务器上限")
		}
		return nil, nil, domain.Invalid("请求体读取失败")
	}
	if len(data) == 0 {
		data = []byte(`{}`)
	} else {
		media, _, e := mime.ParseMediaType(r.Header.Get("Content-Type"))
		if e != nil || media != "application/json" {
			return nil, nil, domain.Err(415, "JSON_REQUIRED", "请求使用 application/json")
		}
	}
	if !utf8.Valid(data) {
		return nil, nil, domain.Invalid("JSON 须使用有效 UTF-8")
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	if e = uniqueJSON(decoder, 0); e != nil {
		return nil, nil, e
	}
	if _, e = decoder.Token(); e != io.EOF {
		return nil, nil, domain.Invalid("请求体只能包含一个 JSON 对象")
	}
	var raw any
	decoder = json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	if decoder.Decode(&raw) != nil {
		return nil, nil, domain.Invalid("JSON 无效")
	}
	if _, ok := raw.(map[string]any); !ok {
		return nil, nil, domain.Invalid("请求体须为 JSON 对象")
	}
	t := reflect.TypeOf(spec.Body)
	if t == nil {
		t = reflect.TypeOf((*service.Empty)(nil))
	}
	if e = strictFields(raw, t.Elem()); e != nil {
		return nil, nil, e
	}
	target := reflect.New(t.Elem()).Interface()
	decoder = json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if decoder.Decode(target) != nil {
		return nil, nil, domain.Invalid("字段类型、时间或名称不符合接口定义")
	}
	canonical, _ := json.Marshal(raw)
	return target, canonical, nil
}
