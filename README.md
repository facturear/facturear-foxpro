# facturear-foxpro

SDK de [facture.ar](https://www.facture.ar) para Visual FoxPro 9. Emite facturas electrónicas de ARCA (ex AFIP) con CAE: A, B, C, E y M, con sus notas de crédito y débito.

- Sin certificados ni WSAA en tu código: el CUIT se configura una vez en facture.ar.
- No duplica facturas: cada pedido lleva una `Idempotency-Key` y los reintentos usan la misma.
- Un solo `.prg`, sin DLL, OCX ni nada para registrar.
- Las pruebas en homologación son gratis y no tienen límite.

*In English: [below](#in-english).*

## Instalación

Necesita Visual FoxPro 9 y Windows 7 SP1 o más nuevo.

1. Bajá [el zip de la versión 0.1.0](https://github.com/facturear/facturear-foxpro/archive/refs/tags/v0.1.0.zip).
2. Copiá `src/facturear.prg` a tu proyecto. Si querés las constantes de ARCA, copiá también `src/facturear.h`.
3. Agregá esta línea donde arranca tu sistema:

```foxpro
SET PROCEDURE TO facturear ADDITIVE
```

Creá una API key en [facture.ar/app/api-keys](https://www.facture.ar/app/api-keys) y guardala en la variable de entorno `FACTUREAR_API_KEY`, o pasala al crear el objeto. La clave define el entorno: con `test_sk_` las facturas son de prueba, sin valor fiscal; con `prod_sk_` son comprobantes reales. Emitir en producción por API necesita un [plan pago](https://www.facture.ar/precios).

## Emitir una factura

```foxpro
loApi = CREATEOBJECT("Facturear")		&& lee FACTUREAR_API_KEY

loDatos = CREATEOBJECT("FacturearInvoice")
loDatos.impTotal = 15000
loDatos.description = "Clase de guitarra"

loFactura = loApi.Invoices.CreateAndWait(loDatos)

loCae = FacturearCaeOf(loFactura)
? loFactura.voucherNumber, loCae.cae
STRTOFILE(loApi.Invoices.Pdf(loFactura.id), "factura.pdf")
```

Solo `impTotal` es obligatorio: el tipo de comprobante, el punto de venta y el concepto salen de la configuración de tu CUIT. Los campos tienen los nombres de ARCA y están todos en la [referencia de la API](https://docs.facture.ar/es/api-reference/index). Las fechas pueden ir como `DATE()`.

Una Factura B a un DNI, con el IVA discriminado y envío por mail:

```foxpro
#INCLUDE facturear.h

loDatos = CREATEOBJECT("FacturearInvoice")
loDatos.invoiceType = FACTURA_B
loDatos.docTipo = DOC_DNI
loDatos.docNro = 30111222
loDatos.condicionIVAReceptorId = 5
loDatos.clientName = "Juan Pérez"
loDatos.impNeto = 10000
loDatos.impIVA = 2100
loDatos.impTotal = 12100
loDatos.AddIva(IVA_21, 10000, 2100)
loDatos.AddEmail("cliente@example.com")
loFactura = loApi.Invoices.CreateAndWait(loDatos)
```

`CreateAndWait` espera a ARCA hasta 60 segundos y mientras tanto la pantalla no responde. Si querés, avisá antes con un `WAIT WINDOW "Pidiendo el CAE..." NOWAIT`.

## Facturar una tabla

Si las columnas se llaman como los campos de la API, cada registro ya es una factura. Lo que está en `.NULL.` no se manda.

```foxpro
loFacturas = CREATEOBJECT("Collection")
SELECT pendientes
SCAN
	SCATTER NAME loFila
	loFacturas.Add(loFila)
ENDSCAN

loLote = loApi.Invoices.CreateBatch(loFacturas, "pedidos-2027-01-04")
loLote = loApi.Batches.Wait(loLote.batchId)
```

El ejemplo completo está en [examples/lote.prg](examples/lote.prg).

## Reintentar sin duplicar

El SDK reintenta solo los cortes, los `5xx` y los `429`, siempre con la misma clave. Si tu proceso se puede caer en el medio, usá una clave propia, por ejemplo el número de pedido, y repetí el mismo pedido con ella:

```foxpro
loFactura = loApi.Invoices.CreateAndWait(loDatos, "pedido-" + TRANSFORM(pedidos.numero))
```

## Errores

Los errores salen con `THROW`. El detalle está en `UserValue`:

```foxpro
TRY
	loFactura = loApi.Invoices.CreateAndWait(loDatos, lcClave)
CATCH TO loEx WHEN VARTYPE(loEx.UserValue) == "O"
	loError = loEx.UserValue
	MESSAGEBOX(loError.Message, 16, loError.Kind)
	* Guardá loError.IdempotencyKey: si reintentás, usá esa misma clave
ENDTRY
```

| `Kind` | Qué pasó | Qué hacer |
| --- | --- | --- |
| `InvoiceRejectedError` | ARCA la rechazó. El motivo está en `Messages` | Corregila y mandala con una clave nueva |
| `BatchTimeoutError` | ARCA todavía no respondió | Seguí el lote con `loApi.Batches.Wait(loError.BatchId)`. No la emitas de nuevo: puede salir autorizada |
| `ApiError` | La API no aceptó el pedido: `Status`, `Code`, `Message`, `Resolution` | Decidí según `Code` |
| `ConnectionError` | No hubo respuesta | Reintentá con `loError.IdempotencyKey` |

Todos traen `IdempotencyKey` si el pedido llevaba una. Si `CreateAndWait` falla después de encolar la factura, reintentá con esa clave: con otra saldría una segunda.

## Todo lo que hace

| Método | Para qué |
| --- | --- |
| `Invoices.Create`, `CreateAndWait`, `CreateBatch` | Emitir una factura o hasta 500 juntas |
| `Invoices.List`, `Get`, `Pdf`, `Xml` | Buscar facturas y bajar el PDF o la respuesta de ARCA |
| `Invoices.Email` | Mandar el PDF por mail |
| `Invoices.Void`, `VoidAndWait` | Anular con una nota de crédito por el total |
| `Batches.Get`, `List`, `Add`, `Wait`, `RetryItem` | Seguir y completar lotes |
| `Webhooks.List`, `Create`, `Update`, `Delete` | Administrar avisos (con clave de producción) |
| `FacturearVerifyWebhook` | Comprobar la firma de un aviso |

Los filtros y los datos sueltos van en un `FacturearObject`, y las respuestas son objetos comunes, con las listas en `Collection`:

```foxpro
loPagina = loApi.Invoices.List(CREATEOBJECT("FacturearObject", "receptor", "Juan", "limit", 5))
FOR lnI = 1 TO loPagina.invoices.Count
	loFactura = loPagina.invoices.Item(lnI)
	? loFactura.voucherNumber, loFactura.amount
ENDFOR
```

`FacturearValue(loFactura, "feCabResp.FeCabResp.CbteTipo", 0)` lee un campo que puede no estar, sin dar error.

## Webhooks

Un sistema de escritorio normalmente no recibe webhooks: seguí el lote con `Batches.Wait`. Si tenés un servidor web hecho en FoxPro, `FacturearVerifyWebhook` comprueba la firma. Necesita el cuerpo tal como llegó, antes de convertirlo de JSON:

```foxpro
loAviso = FacturearVerifyWebhook(lcCuerpo, lcFirma, GETENV("FACTUREAR_WEBHOOK_SECRET"))
IF loAviso.event == "invoice.completed"
	? loAviso.id
ENDIF
```

`lcFirma` es el header `Facturear-Signature`.

## In English

Visual FoxPro 9 SDK for [facture.ar](https://www.facture.ar): issue Argentine electronic invoices (ARCA, formerly AFIP) and get the CAE, without handling WSAA certificates. One `.prg`, nothing to register. Create a free test key at [facture.ar/app/api-keys](https://www.facture.ar/app/api-keys), set `FACTUREAR_API_KEY` and call `loApi.Invoices.CreateAndWait(loDatos)`. Retries reuse the same `Idempotency-Key`, so a network failure never issues the same invoice twice. Test keys run in ARCA homologation, free and without limits; production keys issue real vouchers.

## Más

- [Otros lenguajes](https://github.com/facturear)
- [Facturar desde Claude, ChatGPT o Cursor (MCP)](https://github.com/facturear/facturear-mcp)
- [Documentación](https://docs.facture.ar) y [OpenAPI](https://www.facture.ar/openapi.json)
- Ayuda: [facture.ar/soporte](https://www.facture.ar/soporte)

## Desarrollo

Las pruebas corren en GitHub Actions con el runtime de Visual FoxPro 9 SP2 (09.00.0000.7423), que compila y ejecuta el `.prg` contra un servidor que imita la API y no emite nada. Los pasos están en [ci.yml](.github/workflows/ci.yml). No se probó en Visual FoxPro 8 ni en VFP Advanced.

Los fuentes son ASCII con fin de línea de Windows. Los acentos de los mensajes se arman con `CHR()`.

Licencia MIT.
