# The owner's Android phone (Ziti Mobile Edge): reaches what #admin reaches
# (policies.tf admin_dial). One-time token enrolment, shown as a QR code by
# scripts/ziti-enroll-phone.sh; the key stays in the phone's keystore. A
# lost phone: delete the identity here and apply.
#
# Second factor since 2026-12-28: the certificate, then an Authelia login
# (auth policy phone-authelia below). Ziti Mobile Edge cannot enrol TOTP,
# so an MFA posture check is not an option (it locked the phone out,
# 2026-11-17). external_id is the owner's Authelia sub (the same value as
# the opkssh identity in the node files): the controller maps the
# Authelia ID token to this identity by it. Back to auth_policy_id
# "default" if the app's Authelia login breaks.
resource "ziti_identity" "phone" {
  name            = "phone-mrcode"
  type            = "Default"
  auth_policy_id  = ziti_auth_policy.phone_authelia.id
  external_id     = "4a76133b-3e28-4917-b53e-5f46367f23bc"
  role_attributes = ["mobile"]
}

# Certificate plus an Authelia login (ext-jwt signer authelia) as second
# factor. The controller resolves the Authelia ID token by its sub to the
# identity's external id and refuses a token of anyone else, so the
# identity that uses this policy carries the owner's sub. Needs Ziti Mobile
# Edge for Android v0.26.0 or later (secondary ext-jwt fixed in ziti-sdk-c
# 1.22, #1172); attached since v0.27.1 is on Google Play (2026-12-28). The
# app asks for the login again when the ID token expires:
# 12 h (Authelia client ziti, id_token_lifespan in common.yaml).
resource "ziti_auth_policy" "phone_authelia" {
  name = "phone-authelia"
  primary = {
    cert = {
      allowed             = true
      allow_expired_certs = false
    }
    updb = {
      allowed      = false
      max_attempts = 0
    }
    ext_jwt = {
      allowed         = false
      allowed_signers = []
    }
  }
  secondary = {
    jwt_signer = ziti_external_jwt_signer.authelia.id
  }
}

resource "ziti_service_policy" "mobile_dial" {
  name          = "mobile-dial"
  type          = "Dial"
  semantic      = "AnyOf"
  identityroles = ["#mobile"]
  serviceroles  = ["#admin-services"]
}
