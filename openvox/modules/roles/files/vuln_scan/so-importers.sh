#!/usr/bin/env bash
# SecObserve accounts for the hosts that push their Trivy scans from outside
# (roles::vuln_scan::importers): local user import-<name>, Maintainer of the
# product group "<name> host" and nothing else. Group roles are inherited by
# the group's products, and Maintainer may add products to the group, so the
# importer can create a product for a new compose project, upload into it and
# resolve stale uploads (so-close-stale.sh), but cannot see other hosts.
#
# Runs Django's shell in the backend container rather than the API: the API
# cannot set a password, and checking through it would cost one login per
# importer per Puppet run against SecObserve's login rate limit. The
# credentials reach the container through the environment, never argv.
#
# `check` exits 1 when something would change (the exec's unless), `apply`
# changes it. Needs the groups, so it runs after so-provision.sh.
#
# Usage: so-importers.sh check|apply
# Env:   IMPORTERS_FILE  lines of "<name>:<password>"
#        SO_CONTAINER    default secobserve-backend
set -euo pipefail

mode="${1:-}"
case "$mode" in
  check|apply) ;;
  *) echo "usage: so-importers.sh check|apply" >&2; exit 2 ;;
esac
IMPORTERS_FILE="${IMPORTERS_FILE:?IMPORTERS_FILE is required}"
[ -r "$IMPORTERS_FILE" ] || { echo "so-importers: cannot read $IMPORTERS_FILE" >&2; exit 1; }

SO_MODE="$mode" SO_IMPORTERS="$(cat "$IMPORTERS_FILE")" \
  docker exec -i -e SO_MODE -e SO_IMPORTERS "${SO_CONTAINER:-secobserve-backend}" \
  python manage.py shell --verbosity 0 <<'PY'
import os, sys
from application.access_control.models import User
from application.authorization.services.roles_permissions import Roles
from application.core.models import Product, Product_Member

apply = os.environ["SO_MODE"] == "apply"
drift = 0

def change(message):
    global drift
    drift += 1
    print(("so-importers: " if apply else "so-importers: would ") + message,
          file=sys.stdout if apply else sys.stderr)
    return apply

for line in os.environ["SO_IMPORTERS"].splitlines():
    if not line.strip():
        continue
    name, password = line.split(":", 1)
    username = f"import-{name}"
    group = Product.objects.filter(name=f"{name} host", is_product_group=True).first()
    if group is None:
        print(f"so-importers: product group '{name} host' missing (so-provision.sh)", file=sys.stderr)
        drift += 1
        continue
    user = User.objects.filter(username=username).first()
    if user is None:
        if not change(f"create user {username}"):
            continue
        user = User(username=username, full_name=f"Trivy importer ({name})")
        user.set_password(password)
        user.save()
    if not user.check_password(password) and change(f"set password of {username}"):
        user.set_password(password)
        user.save()
    if (user.is_superuser or user.is_staff or not user.is_active or user.is_external) \
            and change(f"reset flags of {username}"):
        user.is_superuser = user.is_staff = user.is_external = False
        user.is_active = True
        user.save()
    member = Product_Member.objects.filter(product=group, user=user).first()
    if (member is None or member.role != Roles.Maintainer) \
            and change(f"make {username} Maintainer of '{name} host'"):
        Product_Member.objects.update_or_create(product=group, user=user,
                                                defaults={"role": Roles.Maintainer})
    # Membership outside its group would widen the account: report, never
    # fix. Products it created in its group make it their Owner, that's fine.
    others = Product_Member.objects.filter(user=user).exclude(product=group) \
        .exclude(product__product_group=group).count()
    if others:
        print(f"so-importers: {username} is a member of {others} other product(s)", file=sys.stderr)

if not apply and drift:
    sys.exit(1)
if apply:
    print(f"so-importers: {drift} change(s)")
PY
