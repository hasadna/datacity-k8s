# Connect to an instance CKAN Database

execute shell on the ckan pod and run:

```
. /etc/ckan-conf/secrets/secrets.sh
psql $SQLALCHEMY_URL
```

Alternatively, start a port-forward

```
gcloud container clusters get-credentials datacity --zone=europe-west1-d
kubectl port-forward -n ckan-cloud deploy/ckan-cloud-provider-db-proxy-gcloudsql 5432:15432
```