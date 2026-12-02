# Functions

## func handleError(HttpContext, UInt16)

```cangjie
public func handleError(ctx: HttpContext, code: UInt16): Unit
```

Function: A convenient HTTP request handler function for responding to error requests.

Parameters:

- ctx: [HttpContext](http_package_classes.md#class-httpcontext) - HTTP request context.
- code: UInt16 - HTTP response code.

## func notFound(HttpContext)

```cangjie
public func notFound(ctx: HttpContext): Unit
```

Function: A convenient HTTP request handler function for responding with 404 status.

Parameters:

- ctx: [HttpContext](http_package_classes.md#class-httpcontext) - HTTP request context.

## func upgrade(HttpContext)

```cangjie
public func upgrade(ctx: HttpContext): StreamingSocket
```

Function: Obtains a StreamingSocket within the handler, which can be used to support protocol upgrades and handle CONNECT requests.

> - When calling this function, it will first send a response based on ctx.responseBuilder, including only the status code and response headers.
> - When calling this function, it will empty ctx.request.body, making subsequent body.read(...) operations impossible. Any unread body data will remain in the returned StreamingSocket.
> - For a HTTP/2 CONNECT stream, a successful upgrade hands the stream over to the returned StreamingSocket: the stream stays open after the handler returns and can be read from and written to outside the handler; StreamingSocket.close() must be called explicitly when the session ends (resources not closed explicitly are reclaimed when the connection is closed). Likewise, an upgraded HTTP/1.1 connection is owned by the returned StreamingSocket.

Parameters:

- ctx: [HttpContext](http_package_classes.md#class-httpcontext) - Request context.

Return Value:

- StreamingSocket - The underlying connection (a stream for HTTP/2), which can be used for subsequent read/write operations.

Exceptions:

- [HttpException](http_package_exceptions.md#class-httpexception) - Failed to obtain the underlying connection (a stream for HTTP/2).