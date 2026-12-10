<?php

declare(strict_types=1);

namespace Enthusiast\OrderPool\ValueObject;

/**
 * Lead languages an order takes, per country. A country without languages takes every lead.
 */
final readonly class OrderLanguages
{
    /**
     * @param array<string, list<string>> $byCountry
     */
    private function __construct(
        private array $byCountry,
    ) {}

    /**
     * @param array<array-key, mixed> $raw
     */
    public static function fromArray(array $raw): self
    {
        $byCountry = [];
        foreach ($raw as $country => $languages) {
            $codes = array_values(array_unique(array_filter(array_map(self::language(...), (array) $languages))));
            if ($codes === []) {
                continue;
            }
            sort($codes);
            $byCountry[self::country((string) $country)] = $codes;
        }
        ksort($byCountry);

        return new self($byCountry);
    }

    public static function fromJson(?string $json): self
    {
        $raw = $json === null ? null : json_decode($json, true);

        return self::fromArray(is_array($raw) ? $raw : []);
    }

    public static function country(string $country): string
    {
        return strtoupper(trim($country));
    }

    public static function language(string $language): string
    {
        return strtolower(trim($language));
    }

    /**
     * @return array<string, list<string>>
     */
    public function toArray(): array
    {
        return $this->byCountry;
    }

    /**
     * ",BE,BE:fr,BE:nl," lists the limited countries and the languages taken there.
     */
    public function toPool(): string
    {
        $entries = [];
        foreach ($this->byCountry as $country => $languages) {
            $entries[] = $country;
            foreach ($languages as $language) {
                $entries[] = $country . ':' . $language;
            }
        }

        return $entries === [] ? '' : ',' . implode(',', $entries) . ',';
    }
}
