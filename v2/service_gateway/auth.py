import os
import sys
import jwt
from jwt import PyJWKClient
from functools import wraps
from flask import request, jsonify


KEYCLOAK_URL = os.environ.get("KEYCLOAK_URL", "http://keycloak").rstrip("/")
REALM = os.environ.get("KEYCLOAK_REALM", "rsoi")

ISSUER = os.environ.get(
    "KEYCLOAK_ISSUER_URI",
    f"{KEYCLOAK_URL}/realms/{REALM}",
).rstrip("/")

JWKS_URI = os.environ.get(
    "KEYCLOAK_JWKS_URI",
    f"{KEYCLOAK_URL}/realms/{REALM}/protocol/openid-connect/certs",
)

jwks_client = PyJWKClient(JWKS_URI, cache_keys=True, lifespan=300)

def token_required(f):
    @wraps(f)
    def decorated(*args, **kwargs):
        auth_header = request.headers.get("Authorization")
        if not auth_header or not auth_header.startswith("Bearer "):
            print("Missing or invalid Authorization header", file=sys.stderr)
            return jsonify({"message": "Missing or invalid Authorization header"}), 401

        token = auth_header.split(" ")[1]
        try:
            # Получаем ключ для проверки подписи
            try:
                signing_key = jwks_client.get_signing_key_from_jwt(token)
            except Exception:
                print("Unable to fetch signing keys", file=sys.stderr)
                return jsonify({"message": "Unable to fetch signing keys"}), 401

            # Декодируем и валидируем токен
            payload = jwt.decode(
                token,
                signing_key.key,
                algorithms=["RS256"],
                issuer=ISSUER,
                options={"verify_aud": False}, # Keycloak access_token может не иметь aud
            )
        except jwt.ExpiredSignatureError:
            print("Token expired", file=sys.stderr)
            return jsonify({"message": "Token expired"}), 401
        except jwt.InvalidTokenError as e:
            print(f"Invalid token: {e}", file=sys.stderr)
            return jsonify({"message": f"Invalid token: {e}"}), 401
        except Exception:
            print("Unable to validate token", file=sys.stderr)
            return jsonify({"message": "Unable to validate token"}), 401

        # Сохраняем payload в request для дальнейшего использования
        request.jwt_payload = payload
        return f(*args, **kwargs)
    return decorated
