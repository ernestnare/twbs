-module(twbs_text).

-moduledoc """
Text helpers for bytes that come from clients. HTTP's tokens (header
names, schemes, codings, media types) are ASCII and compared without
case, but `string:lowercase/1` and `string:trim/1` expect Unicode and raise
on bytes that aren't UTF-8, which a client can put anywhere. These take
any bytes and only change ASCII.
""".

-export([lower/1, trim/1, utf8/1]).

-spec lower(iodata()) -> binary().
lower(Text) -> << <<(lower_char(Char))>> || <<Char>> <= iolist_to_binary(Text) >>.

lower_char(Char) when Char >= $A, Char =< $Z -> Char + 32;
lower_char(Char) -> Char.

-doc """
The bytes as valid UTF-8, for logs and JSON: UTF-8 stays as it is, and
anything else is read as Latin-1.
""".
-spec utf8(binary()) -> binary().
utf8(Bytes)
->
	case unicode:characters_to_binary(Bytes) of
		Text when is_binary(Text) -> Text;
		_ -> unicode:characters_to_binary(Bytes, latin1)
	end
.

-doc "Spaces, tabs and line ends off both ends.".
-spec trim(iodata()) -> binary().
trim(Text)
->
	Bin = trim_leading(iolist_to_binary(Text)),
	binary:part(Bin, 0, kept(Bin, byte_size(Bin)))
.

trim_leading(<<Char, Rest/binary>>) when Char =:= $\s; Char =:= $\t; Char =:= $\r; Char =:= $\n -> trim_leading(Rest);
trim_leading(Bin) -> Bin.

%% How many bytes are left once the blanks at the end are gone.
kept(_Bin, 0) -> 0;
kept(Bin, Size)
->
	case binary:at(Bin, Size - 1) of
		Char when Char =:= $\s; Char =:= $\t; Char =:= $\r; Char =:= $\n -> kept(Bin, Size - 1);
		_ -> Size
	end
.
