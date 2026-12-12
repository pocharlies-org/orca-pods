# orca-pods

Sistema de pods de workers de Orca: ejecuta un worker de Orca en su propio pod del clúster (namespace dedicado, receta `environmentRecipes` de Orca que crea, suspende, reanuda y destruye el pod por GitOps), con el emparejamiento con el daemon `orca-atlantic`, los secretos del rol por ExternalSecret y el estado del daemon en Longhorn. Nace de la prueba de concepto de INFRA-1748; es instalable como chart de Helm para poder portarlo fuera de esta casa.
