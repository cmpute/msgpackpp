> beta version, not yet released.

# MessagePack++ specification

MessagePack++ (abbr. msgpack++ or msgpackpp) is an object serialization specification like JSON, derived from vanilla MessagePack.

There are a few motivations for creating MessagePack++:
1. To pack data in the most space-efficient way
2. To be compatible with MessagePack as much as possible
3. To be able to pack modern data structures

MessagePack++ has two concepts: **type system** and **formats**.

Serialization is conversion from application objects into MessagePack++ formats via MessagePack++ type system.

Deserialization is conversion from MessagePack++ formats into application objects via MessagePack++ type system.

    Serialization:
        Application objects
        -->  MessagePack++ type system
        -->  MessagePack++ formats (byte array)

    Deserialization:
        MessagePack++ formats (byte array)
        -->  MessagePack++ type system
        -->  Application objects

This document describes the MessagePack++ type system, MessagePack++ formats and conversion of them.

## Versioning

> MessagePack++ is now in alpha-stage.

The majority of MessagePack++ spec is considered stable when it's officially released (with the git tag "stable"). The spec has two parts with two lifecycles:

- `spec-basic.md` is the stable part. It is frozen when MessagePack++ is officially released, and does not change afterwards.
- `spec-ext.md` is the versioned part. The extension types, especially the officially reserved ones, can still be added and refined after the release, so it is versioned by the date of its last change, the year and month (like `2502` for February 2025). A new version adds extension types, and changes existing ones only backward compatibly: whatever a decoder of one version reads, the decoders of the later versions read the same way.

## Compatibility

Ths MessagePack++ is fully compatible with the vanilla MessagePack format except for the extension types. If no extension types are used, the MessagePack++ serializers and deserializers can directly handle MessagePack data. Nevertheless, it's still recommended for MessagePack++ implementations to offer an "compatible mode" to enable and disable compatibility with MessagePack. 

Please refer to the Serialization and Deserialization sections for the recommendations on how to implement the MessagePack-compatible mode.

## Type system

* Types
  * **Integer** represents an integer
  * **Nil** represents nil
  * **Boolean** represents true or false
  * **Float** represents a IEEE 754 compliant floating point number including NaN and Infinity
  * **Complex** represents a complex number holding two floating point elements
  * **Raw**
      * **String** extending Raw type represents a UTF-8 string
      * **Binary** extending Raw type represents a byte array
  * **Array** represents a sequence of objects
  * **Map** represents key-value pairs of objects
  * **Extension** represents a tuple of type information and a byte array where type information is an integer whose meaning is defined by applications or MessagePack++ specification. The extensions types officially defined by MessagePack++ include:
      * **Timestamp** represents an instantaneous point on the time-line in the world that is independent from time zones or calendars. Maximum precision is nanoseconds.
      * **Arbitrary Precision Number** represents a number with arbitrary numerical precisions. It includes integers, binary floats and decimal floats.
      * **Typed Array** represents a sequence or nested sequences of values with the same type.
      * **Container** represent a marker noting that the content of the byte array is still a Msgpack++ representation.

### Type formats

Please refer to the [basic formats page](./spec-basic.md) for the definitions of the types.

### Limitation

* a value of an Integer object is limited from `-(2^63)` upto `(2^64)-1`
* maximum length of a Binary object is `(2^64)-1`
* maximum byte size of a String object is `(2^32)-1`
* String objects may contain invalid byte sequence and the behavior of a deserializer depends on the actual implementation when it received invalid byte sequence
    * Deserializers should provide functionality to get the original byte array so that applications can decide how to handle the object
* maximum number of elements of an Array object is `(2^32)-1`
* maximum number of key-value associations of a Map object is `(2^32)-1`

### Extension types

MessagePack++ allows applications to define application-specific types using the Extension type.
Extension type consists of an integer and a byte array where the integer represents a kind of types and the byte array represents data.

Applications can assign `0` to `127` to store application-specific type information. An example usage is that application defines `type = 0` as the application's unique type system, and stores name of a type and values of the type at the payload.

MessagePack++ reserves `-1` to `-128` for future extension to add predefined types. These types will be added to exchange more types without using pre-shared statically-typed schema across different programming environments.

    [0, 127]: application-specific types
    [-128, -1]: reserved for offcial predefined types

Because extension types are intended to be added, old applications may not implement all of them. However, they can still handle such type as one of Extension types. Therefore, applications can decide whether they reject unknown Extension types, accept as opaque data, or transfer to another application without touching payload of them.

Please refer to the [extension types pages](./spec-ext.md) for the definitions and formats of the  offcial types defined by far.

## Serialization: type to format conversion

MessagePack++ serializers convert MessagePack++ types into formats as following:

source types | output format
------------ | ---------------------------------------------------------------------------------------
Integer      | int format family (positive fixint, negative fixint, int 8/16/32/64 or uint 8/16/32/64) and apint extension family (positive apint and negative apint)
Nil          | nil
Boolean      | bool format family (false or true)
Float        | float format family (float 32/64) and apfloat extension family
Complex      | complex format family (complex 64 or complex 128)
String       | str format family (fixstr or str 8/16/32)
Binary       | bin format family (bin 8/16/32/64)
Array        | array format family (fixarray or array 16/32)
Map          | map format family (fixmap or map 16/32)
Timestamp    | timestamp format family (timestamp 32 in fixext 4, timestamp 64 in fixext 8, or timestamp 96 in ext 8)
Extension    | ext format family (fixext or ext 8/16/32/64)

If an object can be represented in multiple possible output formats, serializers SHOULD use the format which represents the data in the smallest number of bytes.

### Recommended behavior for MessagePack compatible mode

Vanilla MessagePack reads the bytes `0xd4` to `0xd8` as other formats, and gives no meaning to the extension types that MessagePack++ defines. Compatible mode writes output that vanilla MessagePack reads completely:

- Serialize complex, bin 64, ext 64, apint, apfloat, apdecimal, typed arrays, and containers: throw error
- Serialize an int that does not fit the int format family: throw error
- Serialize a float wider than 64 bits: convert to float 64 when that is exact, throw error otherwise
- Serialize timestamp: use the MessagePack layout, which is fixext 4 (`0xd6 0xff`), fixext 8 (`0xd7 0xff`), or ext 8
- Serialize any other fixext: convert to ext 8
- Serialize other types: same as before

### File extension

If an object serialized by msgpackpp is to be stored in a file, the object should be wrapped by the packed_msg or deflate_msg format (see [their definitons here](./spec-ext.md#Container%20extension%20types)). The recommended file extension for msgpackpp data is `.mppk`.

## Deserialization: format to type conversion

MessagePack++ deserializers convert MessagePack++ formats into types as following:

source formats                                                       | output type
-------------------------------------------------------------------- | -----------
positive fixint, negative fixint, int 8/16/32/64 and uint 8/16/32/64 | Integer
nil                                                                  | Nil
false and true                                                       | Boolean
float 32/64                                                          | Float
complex 64 and complex 128                                            | Complex
fixstr and str 8/16/32                                               | String
bin 8/16/32/64                                                       | Binary
fixarray and array 16/32                                             | Array
fixmap, map 16/32                                                    | Map
timestamp (fixext 4, fixext 8, or ext 8 of ext id -1)                | Timestamp
apint (ext of id -2 or -3)                                           | Integer
apfloat (ext of id -4)                                               | Float
fixext and ext 8/16/32/64                                            | Extension

The type system has no type of its own for the rest of the official extension types — ap_decimal (`-5`), the containers packed_msg (`-9`) and deflated_msg (`-10`), and the typed arrays (`-11` to `-14`) — so an implementation gives them the types its language has for them: a decimal type, the message inside, an array library. An extension id that an implementation does not know stays Extension.

### Recommended behavior for MessagePack compatible mode

- Deserialize data with bytes `0xd4`, `0xd5`, and `0xd8`: throw an error
- Deserialize `0xd6` and `0xd7` as fixext 4 and fixext 8, which is what they are in MessagePack, where they hold the 32-bit and 64-bit timestamps
- Deserialize other types: same as before
