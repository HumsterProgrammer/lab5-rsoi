import os
import math
from datetime import date
import requests
from flask import Flask, request, jsonify
from auth import token_required
import secrets
from urllib.parse import urlencode
from flask import session

app = Flask(__name__)
app.secret_key = os.environ.get("FLASK_SECRET_KEY", "dev-secret-change-me")


RESERVATION_URL = os.environ.get("RESERVATION_URL", "http://reservation:8070").rstrip("/")
PAYMENT_URL     = os.environ.get("PAYMENT_URL",     "http://payment:8060").rstrip("/")
LOYALTY_URL     = os.environ.get("LOYALTY_URL",     "http://loyalty:8050").rstrip("/")


# Keycloak: внутренний URL для серверных запросов (token exchange)
KEYCLOAK_INTERNAL_URL = os.environ.get("KEYCLOAK_URL", "http://keycloak").rstrip("/")

# Keycloak: публичный URL для редиректа браузера (через Ingress)
KEYCLOAK_PUBLIC_URL = os.environ.get("KEYCLOAK_PUBLIC_URL", "http://keycloak.local").rstrip("/")

# Публичный URL самого gateway — из него строится redirect_uri
GATEWAY_PUBLIC_URL = os.environ.get("GATEWAY_PUBLIC_URL", "http://gateway.local").rstrip("/")

KEYCLOAK_REALM = os.environ.get("KEYCLOAK_REALM", "rsoi")
KEYCLOAK_CLIENT_ID = os.environ.get("KEYCLOAK_CLIENT_ID", "gateway-client")
KEYCLOAK_CLIENT_SECRET = os.environ.get("KEYCLOAK_CLIENT_SECRET", "")




def _keycloak_auth_endpoint():
    return f"{KEYCLOAK_PUBLIC_URL}/realms/{KEYCLOAK_REALM}/protocol/openid-connect/auth"


def _keycloak_token_endpoint():
    return f"{KEYCLOAK_INTERNAL_URL}/realms/{KEYCLOAK_REALM}/protocol/openid-connect/token"


@app.route("/api/v1/authorize", methods=["GET"])
def authorize():
    """
    OAuth2 Authorization Code flow: точка входа.
    Не защищена JWT (исключение из README).
    Редиректит браузер на Keycloak.
    """
    redirect_uri = f"{GATEWAY_PUBLIC_URL}/api/v1/callback"
    state = secrets.token_urlsafe(32)
    session["oauth_state"] = state
    session["oauth_redirect_uri"] = redirect_uri

    params = {
        "client_id": KEYCLOAK_CLIENT_ID,
        "redirect_uri": redirect_uri,
        "response_type": "code",
        "scope": "openid profile email",
        "state": state,
    }
    return redirect(f"{_keycloak_auth_endpoint()}?{urlencode(params)}", code=302)


@app.route("/api/v1/callback", methods=["GET"])
def callback():
    """
    OAuth2 Authorization Code flow: callback.
    Не защищён JWT (исключение из README).
    Обменивает code на токены через внутренний URL Keycloak.
    """
    # Keycloak мог вернуть ошибку вместо code
    error = request.args.get("error")
    if error:
        return jsonify({
            "error": error,
            "error_description": request.args.get("error_description", error),
        }), 400

    code = request.args.get("code")
    state = request.args.get("state")
    if not code:
        return jsonify({
            "error": "invalid_request",
            "error_description": "missing code",
        }), 400

    expected_state = session.pop("oauth_state", None)
    redirect_uri = session.pop("oauth_redirect_uri", None) \
        or f"{GATEWAY_PUBLIC_URL}/api/v1/callback"

    if not expected_state or state != expected_state:
        return jsonify({
            "error": "invalid_state",
            "error_description": "state mismatch",
        }), 400

    data = {
        "grant_type": "authorization_code",
        "code": code,
        "redirect_uri": redirect_uri,
        "client_id": KEYCLOAK_CLIENT_ID,
        "client_secret": KEYCLOAK_CLIENT_SECRET,
    }
    try:
        r = requests.post(
            _keycloak_token_endpoint(),
            data=data,
            headers={"Content-Type": "application/x-www-form-urlencoded"},
            timeout=15,
        )
    except requests.RequestException as e:
        return jsonify({
            "error": "upstream_error",
            "error_description": str(e),
        }), 502

    if r.status_code != 200:
        return jsonify({
            "error": "token_exchange_failed",
            "error_description": r.text,
        }), 502

    tokens = r.json()
    return jsonify({
        "access_token": tokens.get("access_token"),
        "id_token": tokens.get("id_token"),
        "refresh_token": tokens.get("refresh_token"),
        "token_type": tokens.get("token_type"),
        "expires_in": tokens.get("expires_in"),
    }), 200









def _get(url, headers=None, timeout=30):
    return requests.get(url, headers=headers, timeout=timeout)


def _post(url, headers=None, json_body=None, timeout=30):
    return requests.post(url, headers=headers, json=json_body, timeout=timeout)


def _err(message, status):
    return jsonify({"message": message}), status


def _auth_headers():
    return {"Authorization": request.headers.get("Authorization")}

def _payment_info(payment_uid):
    try:
        r = _get(f"{PAYMENT_URL}/api/v1/payments/{payment_uid}",
                 headers=_auth_headers(), timeout=30)
    except requests.RequestException:
        return None
    if r.status_code != 200:
        return None
    return r.json()


def _assemble_reservation(raw):
    """Превращает ответ Reservation в публичный формат: добавляет payment."""
    payment = _payment_info(raw["paymentUid"]) or {"status": "PAID", "price": 0}
    return {
        "reservationUid": raw["reservationUid"],
        "hotel": raw["hotel"],
        "startDate": raw["startDate"],
        "endDate": raw["endDate"],
        "status": raw["status"],
        "payment": {"status": payment.get("status", "PAID"), "price": payment.get("price", 0)},
    }


# ============ EXTERNAL ============

@app.route("/manage/health", methods=["GET"])
def health():
    return "Up", 200


@app.route("/api/v1/hotels", methods=["GET"])
@token_required
def get_hotels():
    try:
        r = _get(
            f"{RESERVATION_URL}/api/v1/hotels",
            headers={"Authorization": request.headers.get("Authorization")},
            timeout=30,
        )
    except requests.RequestException as e:
        return _err(f"Reservation service unavailable: {e}", 502)
    if r.status_code != 200:
        return _err(r.json().get("message", "Error"), r.status_code)
    return jsonify(r.json()), 200


@app.route("/api/v1/loyalty", methods=["GET"])
@token_required 
def get_loyalty():
    #username = request.headers.get("X-User-Name")
    username = request.jwt_payload.get("preferred_username")
    if not username:
        return _err("Username not found in token", 401)
    try:
        r = _get(f"{LOYALTY_URL}/api/v1/loyalty", headers=_auth_headers()) #{"X-User-Name": username})
    except requests.RequestException as e:
        return _err(f"Loyalty service unavailable: {e}", 502)
    if r.status_code != 200:
        return _err(r.json().get("message", "Error"), r.status_code)
    return jsonify(r.json()), 200


@app.route("/api/v1/reservations", methods=["GET"])
@token_required 
def list_reservations():
    #username = request.headers.get("X-User-Name")
    username = request.jwt_payload.get("preferred_username")
    if not username:
        return _err("Username not found in token", 401)
    try:
        r = _get(f"{RESERVATION_URL}/api/v1/reservations",
                 headers={"Authorization": request.headers.get("Authorization")}) #{"X-User-Name": username})
    except requests.RequestException as e:
        return _err(f"Reservation service unavailable: {e}", 502)
    if r.status_code != 200:
        return _err(r.json().get("message", "Error"), r.status_code)
    return jsonify([_assemble_reservation(x) for x in r.json()]), 200


@app.route("/api/v1/reservations/<uuid:reservation_uid>", methods=["GET"])
@token_required 
def get_reservation(reservation_uid):
    #username = request.headers.get("X-User-Name")
    username = request.jwt_payload.get("preferred_username")
    if not username:
        return _err("Username not found in token", 401)
    try:
        r = _get(f"{RESERVATION_URL}/api/v1/reservations/{reservation_uid}",
                 headers={"Authorization": request.headers.get("Authorization")}) #{"X-User-Name": username})
    except requests.RequestException as e:
        return _err(f"Reservation service unavailable: {e}", 502)
    if r.status_code != 200:
        return _err(r.json().get("message", "Error"), r.status_code)
    return jsonify(_assemble_reservation(r.json())), 200


@app.route("/api/v1/me", methods=["GET"])
@token_required 
def get_me():
    #username = request.headers.get("X-User-Name")
    username = request.jwt_payload.get("preferred_username")
    if not username:
        return _err("Username not found in token", 401)
    try:
        r_res = _get(f"{RESERVATION_URL}/api/v1/reservations",
                     headers={"Authorization": request.headers.get("Authorization")}) #{"X-User-Name": username})
        r_loy = _get(f"{LOYALTY_URL}/api/v1/loyalty",
                     headers={"Authorization": request.headers.get("Authorization")}) #{"X-User-Name": username})
    except requests.RequestException as e:
        return _err(f"Upstream service unavailable: {e}", 502)
    if r_loy.status_code != 200:
        return _err(r_loy.json().get("message", "User not found"), r_loy.status_code)
    if r_res.status_code != 200:
        return _err(r_res.json().get("message", "Error"), r_res.status_code)
    reservations = [_assemble_reservation(x) for x in r_res.json()]
    loyalty = r_loy.json()
    return jsonify({
        "reservations": reservations,
        "loyalty": {
            "status": loyalty["status"],
            "discount": loyalty["discount"],
            "reservationCount": loyalty["reservationCount"],
        },
    }), 200


@app.route("/api/v1/reservations", methods=["POST"])
@token_required 
def create_reservation():
    """
    Оркестрация:
      1. Reservation: получить отель по hotelUid.
      2. Loyalty:     получить скидку пользователя.
      3. Gateway:     посчитать ночи, total, final_price.
      4. Payment:     создать платёж → paymentUid.
      5. Reservation: создать бронь с paymentUid.
      6. Loyalty:     increment reservationCount.
      7. Собрать ответ.
    """
    #username = request.headers.get("X-User-Name")
    username = request.jwt_payload.get("preferred_username")
    if not username:
        return _err("Username not found in token", 401)
    data = request.get_json(silent=True) or {}
    hotel_uid = data.get("hotelUid")
    start_date_str = data.get("startDate")
    end_date_str = data.get("endDate")
    if not all([hotel_uid, start_date_str, end_date_str]):
        return _err("hotelUid, startDate, endDate are required", 400)
    try:
        sd = date.fromisoformat(start_date_str)
        ed = date.fromisoformat(end_date_str)
    except (ValueError, TypeError):
        return _err("Invalid date format", 400)
    if sd >= ed:
        return _err("startDate must be before endDate", 400)

    # 1. Hotel
    try:
        r = _get(f"{RESERVATION_URL}/api/v1/hotels/{hotel_uid}", headers=_auth_headers())
    except requests.RequestException as e:
        return _err(f"Reservation service unavailable: {e}", 502)
    if r.status_code != 200:
        return _err("Hotel not found", 400)
    hotel = r.json()

    # 2. Loyalty
    try:
        r = _get(f"{LOYALTY_URL}/api/v1/loyalty",
                 headers={"Authorization": request.headers.get("Authorization")})#{"X-User-Name": username})
    except requests.RequestException as e:
        return _err(f"Loyalty service unavailable: {e}", 502)
    if r.status_code != 200:
        return _err(r.json().get("message", "User not found"), r.status_code)
    loyalty = r.json()
    discount = int(loyalty["discount"])

    # 3. Compute
    nights = (ed - sd).days
    total = hotel["price"] * nights
    final_price = math.ceil(total * (100 - discount) / 100)

    # 4. Payment
    try:
        r = _post(f"{PAYMENT_URL}/api/v1/payments", headers=_auth_headers(), json_body={"price": final_price})
    except requests.RequestException as e:
        return _err(f"Payment service unavailable: {e}", 502)
    if r.status_code != 200:
        return _err(r.json().get("message", "Payment error"), r.status_code)
    payment = r.json()
    payment_uid = payment["paymentUid"]

    # 5. Reservation
    try:
        r = _post(
            f"{RESERVATION_URL}/api/v1/reservations",
            headers=_auth_headers(),#{"X-User-Name": username},
            json_body={
                "hotelUid": hotel_uid,
                "paymentUid": payment_uid,
                "startDate": start_date_str,
                "endDate": end_date_str,
            },
        )
    except requests.RequestException as e:
        return _err(f"Reservation service unavailable: {e}", 502)
    if r.status_code != 200:
        return _err(r.json().get("message", "Reservation error"), r.status_code)
    reservation = r.json()

    # 6. Increment loyalty (best-effort: бронь уже создана)
    try:
        _post(f"{LOYALTY_URL}/api/v1/loyalty/increment",
              #headers={"X-User-Name": username})
              headers=_auth_headers())
    except requests.RequestException:
        pass

    # 7. Response
    return jsonify({
        "reservationUid": reservation["reservationUid"],
        "hotelUid": hotel_uid,
        "startDate": start_date_str,
        "endDate": end_date_str,
        "discount": discount,
        "status": reservation["status"],
        "payment": {"status": payment["status"], "price": payment["price"]},
    }), 200


@app.route("/api/v1/reservations/<uuid:reservation_uid>", methods=["DELETE"])
@token_required 
def delete_reservation(reservation_uid):
    """
    Оркестрация:
      1. Reservation: пометить CANCELED → отдаёт paymentUid.
      2. Payment:     cancel.
      3. Loyalty:     decrement.
    """
    #username = request.headers.get("X-User-Name")
    username = request.jwt_payload.get("preferred_username")
    if not username:
        return _err("Username not found in token", 401)

    # 1. Cancel reservation
    try:
        r = requests.delete(
            f"{RESERVATION_URL}/api/v1/reservations/{reservation_uid}",
            #headers={"X-User-Name": username}, timeout=30,
            headers=_auth_headers(), timeout=30,
        )
    except requests.RequestException as e:
        return _err(f"Reservation service unavailable: {e}", 502)
    if r.status_code != 200:
        return _err(r.json().get("message", "Reservation error"), r.status_code)
    payment_uid = r.json()["paymentUid"]

    # 2. Cancel payment
    try:
        _post(f"{PAYMENT_URL}/api/v1/payments/{payment_uid}/cancel", headers=_auth_headers())
    except requests.RequestException:
        pass

    # 3. Decrement loyalty
    try:
        _post(f"{LOYALTY_URL}/api/v1/loyalty/decrement",
              #headers={"X-User-Name": username})
              headers={"Authorization": request.headers.get("Authorization")})
    except requests.RequestException:
        pass

    return "", 204


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080)
