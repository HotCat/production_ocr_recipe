module SerialNumberFilter where

import Data.Char (isSpace)
import Data.List (isPrefixOf, nub, tails)

data SerialNumberFilter = SerialNumberFilter
  { serialPrefix :: String
  , serialLength :: Int
  } deriving (Eq, Show, Read)

defaultSerialNumberFilter :: SerialNumberFilter
defaultSerialNumberFilter = SerialNumberFilter "HS" 16

-- These are ordinary per-profile Scheme properties, loaded by the same
-- TextHub1/CombHub1 bindings used by the ROI controls.
serialNumberFilterProfile :: SerialNumberFilter -> String
serialNumberFilterProfile (SerialNumberFilter prefix size) =
  "  (load-system-property all-controls-references \"serial-number-prefix\" \"" ++
  concatMap escape prefix ++ "\")\n" ++
  "  (load-system-property all-controls-references \"serial-number-total-length\" " ++ show size ++ ")\n"
  where escape '"' = "\\\""
        escape '\\' = "\\\\"
        escape '\n' = "\\n"
        escape '\r' = "\\r"
        escape '\t' = "\\t"
        escape c = [c]

asciiDigit :: Char -> Bool
asciiDigit c = c >= '0' && c <= '9'

asciiAlphaNumeric :: Char -> Bool
asciiAlphaNumeric c = asciiDigit c || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')

validateSerialNumberFilter :: SerialNumberFilter -> Either String ()
validateSerialNumberFilter (SerialNumberFilter prefix size)
  | null prefix || not (all asciiAlphaNumeric prefix) = Left "序列号前缀必须为非空英文字母或数字（区分大小写）"
  | size <= length prefix || size > 128 = Left "序列号总长度必须大于前缀长度且不超过128"
  | otherwise = Right ()

-- Preserve punctuation: deleting it could turn an invalid numeric body into
-- a valid serial. Ignore OCR layout whitespace, and accept unrelated text
-- outside the fixed-length prefix + decimal body. Never truncate an extra digit.
extractSerialNumber :: SerialNumberFilter -> String -> Either String String
extractSerialNumber settings@(SerialNumberFilter prefix size) raw = do
  validateSerialNumberFilter settings
  let normalized = filter (not . isSpace) raw
      candidates = nub
        [ take size suffix
        | suffix <- tails normalized
        , prefix `isPrefixOf` suffix
        , let body = take (size - length prefix) (drop (length prefix) suffix)
        , length body == size - length prefix
        , all asciiDigit body
        , not (maybe False asciiDigit (first (drop size suffix)))
        ]
  case candidates of
    [serial] -> Right serial
    [] -> Left ("序列号格式不符：需要前缀 " ++ prefix ++ "，总长度 " ++ show size ++
                "（前缀后必须为" ++ show (size - length prefix) ++ "位数字）")
    _ -> Left "识别到多个不同的有效序列号，请缩小识别区域"
  where first [] = Nothing
        first (c:_) = Just c
