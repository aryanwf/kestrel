"""Extra labels on top of AutoVision's 897: India, all BMW / Mercedes, supercars, more older generations.

Entry: (model, generation, year_start, year_end[, [model aliases for prompts]]).
Generation codes and years come from manufacturer/Wikipedia model histories (spot-checked, not machine-verified);
year_end 2026 means "still on sale". Overlaps with AutoVision's labels are dropped in build_taxonomy.py.
"""

# make display name -> aliases used in prompts (first one is the display name)
MAKE_ALIASES = {
    "Maruti Suzuki": ["Maruti Suzuki", "Maruti"],
    "Mercedes-Benz": ["Mercedes-Benz", "Mercedes"],
    "Mercedes-AMG": ["Mercedes-AMG", "AMG", "Mercedes"],
    "Rolls-Royce": ["Rolls-Royce", "Rolls Royce"],
    "Land Rover": ["Land Rover"],
    "Chevrolet": ["Chevrolet", "Chevy"],
    "Volkswagen": ["Volkswagen", "VW"],
    "Skoda": ["Skoda", "Škoda"],
    "Hindustan": ["Hindustan Motors", "Hindustan"],
}

EXTRA = {}

# ---------------------------------------------------------------- India
EXTRA["Maruti Suzuki"] = [
    ("800", "", 2000, 2014), ("Omni", "", 2000, 2019), ("Gypsy", "", 2000, 2019), ("Zen", "", 2000, 2006), ("Zen Estilo", "", 2006, 2014),
    ("Esteem", "", 2000, 2008), ("Alto", "1st gen", 2000, 2012), ("Alto 800", "", 2012, 2024), ("Alto K10", "1st gen", 2010, 2019),
    ("Alto K10", "2nd gen", 2022, 2026),
    ("Wagon R", "1st gen", 2000, 2010), ("Wagon R", "2nd gen", 2010, 2019), ("Wagon R", "3rd gen", 2019, 2026),
    ("Swift", "1st gen", 2005, 2011), ("Swift", "2nd gen", 2011, 2017), ("Swift", "3rd gen", 2018, 2023), ("Swift", "4th gen", 2024, 2026),
    ("Dzire", "1st gen", 2008, 2012, ["Swift Dzire"]), ("Dzire", "2nd gen", 2012, 2017, ["Swift Dzire"]),
    ("Dzire", "3rd gen", 2017, 2024), ("Dzire", "4th gen", 2024, 2026),
    ("Ritz", "", 2009, 2017), ("A-Star", "", 2008, 2014), ("SX4", "", 2007, 2014),
    ("Baleno", "1st gen", 2000, 2007), ("Baleno", "2nd gen", 2015, 2021), ("Baleno", "facelift", 2022, 2026),
    ("Celerio", "1st gen", 2014, 2021), ("Celerio", "2nd gen", 2021, 2026), ("S-Presso", "", 2019, 2026),
    ("Ignis", "", 2017, 2026), ("Ertiga", "1st gen", 2012, 2018), ("Ertiga", "2nd gen", 2018, 2026), ("XL6", "", 2019, 2026),
    ("Vitara Brezza", "", 2016, 2022, ["Brezza"]), ("Brezza", "", 2022, 2026), ("Grand Vitara", "", 2022, 2026),
    ("Grand Vitara", "2nd gen", 2005, 2012), ("Fronx", "", 2023, 2026), ("Jimny", "5-door", 2023, 2026),
    ("Ciaz", "", 2014, 2018), ("Ciaz", "facelift", 2018, 2026), ("Eeco", "", 2010, 2026), ("Invicto", "", 2023, 2026),
    ("Victoris", "", 2025, 2026), ("e Vitara", "", 2025, 2026), ("Super Carry", "", 2016, 2026),
]
EXTRA["Tata"] = [
    ("Nano", "", 2008, 2018), ("Indica", "1st gen", 2000, 2004), ("Indica", "V2", 2004, 2018), ("Indica Vista", "", 2008, 2018),
    ("Indigo", "", 2002, 2008), ("Indigo CS", "", 2008, 2018), ("Indigo Marina", "", 2006, 2016), ("Manza", "", 2009, 2015),
    ("Zest", "", 2014, 2019), ("Bolt", "", 2014, 2019), ("Tiago", "", 2016, 2019), ("Tiago", "facelift", 2020, 2026),
    ("Tiago EV", "", 2022, 2026), ("Tigor", "", 2017, 2020), ("Tigor", "facelift", 2020, 2026), ("Tigor EV", "", 2019, 2026),
    ("Altroz", "", 2020, 2024), ("Altroz", "facelift", 2025, 2026), ("Punch", "", 2021, 2026), ("Punch EV", "", 2024, 2026),
    ("Nexon", "1st gen", 2017, 2019), ("Nexon", "facelift", 2020, 2023), ("Nexon", "2nd facelift", 2023, 2026), ("Nexon EV", "", 2020, 2026),
    ("Harrier", "1st gen", 2019, 2022), ("Harrier", "facelift", 2023, 2026), ("Harrier EV", "", 2025, 2026),
    ("Safari Storme", "", 2012, 2019), ("Safari", "1st gen", 2000, 2012), ("Safari", "2nd gen", 2021, 2023), ("Safari", "facelift", 2023, 2026),
    ("Hexa", "", 2016, 2020), ("Curvv", "", 2024, 2026), ("Curvv EV", "", 2024, 2026), ("Sierra", "", 2025, 2026),
    ("Sumo", "", 2000, 2019), ("Sumo Victa", "", 2004, 2019), ("Aria", "", 2010, 2017), ("Venture", "", 2011, 2016),
    ("Xenon", "", 2008, 2018), ("Yodha", "", 2015, 2022), ("Intra", "", 2018, 2026), ("Ace", "", 2005, 2026, ["Chhota Hathi"]),
    ("Magic", "", 2007, 2026), ("Winger", "", 2011, 2026), ("407", "", 2000, 2026),
]
EXTRA["Mahindra"] = [
    ("Scorpio", "1st gen", 2002, 2006), ("Scorpio", "2nd gen", 2006, 2014), ("Scorpio", "3rd gen", 2014, 2022), ("Scorpio Classic", "", 2022, 2026),
    ("Scorpio-N", "", 2022, 2026), ("Scorpio Getaway", "", 2006, 2018),
    ("Thar", "1st gen", 2010, 2020), ("Thar", "2nd gen", 2020, 2026), ("Thar Roxx", "", 2024, 2026),
    ("XUV300", "", 2019, 2023), ("XUV 3XO", "", 2024, 2026, ["XUV3XO"]), ("XUV400", "", 2023, 2026),
    ("XUV500", "1st gen", 2011, 2018), ("XUV500", "facelift", 2018, 2021), ("XUV700", "", 2021, 2026), ("XUV 7XO", "", 2026, 2026),
    ("Bolero", "", 2000, 2020), ("Bolero", "facelift", 2020, 2026), ("Bolero Neo", "", 2021, 2026), ("Marazzo", "", 2018, 2023),
    ("KUV100", "", 2016, 2022), ("TUV300", "", 2015, 2019), ("TUV300 Plus", "", 2018, 2020), ("Xylo", "", 2009, 2019),
    ("Quanto", "", 2012, 2016), ("Verito", "", 2007, 2019, ["Logan"]), ("Verito Vibe", "", 2011, 2019), ("e2o", "", 2013, 2019),
    ("Bolero Pik-Up", "", 2000, 2026, ["Bolero Camper"]), ("Jeeto", "", 2015, 2026), ("Supro", "", 2015, 2026), ("Imperio", "", 2018, 2020),
    ("BE 6", "", 2025, 2026), ("XEV 9e", "", 2025, 2026), ("XEV 9S", "", 2025, 2026),
]
EXTRA["Hyundai"] = [
    ("Santro Xing", "", 2000, 2014, ["Santro"]), ("Santro", "2nd gen", 2018, 2022), ("Eon", "", 2011, 2019), ("i10", "1st gen india", 2007, 2013),
    ("Grand i10", "", 2013, 2019), ("Grand i10 Nios", "", 2019, 2023), ("Grand i10 Nios", "facelift", 2023, 2026),
    ("Elite i20", "", 2014, 2020), ("i20", "2nd gen", 2020, 2023), ("i20", "facelift", 2023, 2026), ("Aura", "", 2020, 2026),
    ("Xcent", "", 2014, 2019), ("Accent", "", 2000, 2013), ("Getz", "", 2004, 2010), ("Verna", "Transform", 2006, 2010),
    ("Verna", "Fluidic", 2011, 2017), ("Verna", "4th gen", 2017, 2023), ("Verna", "5th gen", 2023, 2026),
    ("Venue", "2nd gen", 2025, 2026), ("Creta", "1st gen", 2015, 2020), ("Creta", "2nd gen", 2020, 2023), ("Creta", "facelift", 2024, 2026),
    ("Creta Electric", "", 2025, 2026), ("Alcazar", "", 2021, 2024), ("Alcazar", "facelift", 2024, 2026), ("Exter", "", 2023, 2026),
    ("Elantra", "5th gen", 2012, 2016), ("Sonata", "Embera", 2004, 2012), ("Tucson", "4th gen india", 2022, 2026),
]
EXTRA["Kia"] = [
    ("Seltos", "1st gen", 2019, 2023), ("Seltos", "facelift", 2023, 2026), ("Seltos", "2nd gen", 2026, 2026), ("Sonet", "", 2020, 2023),
    ("Sonet", "facelift", 2024, 2026), ("Carens", "", 2022, 2026), ("Carens Clavis", "", 2025, 2026), ("Carnival", "KA4", 2020, 2023),
    ("Carnival", "KA4 facelift", 2024, 2026), ("Syros", "", 2025, 2026), ("EV6", "facelift", 2025, 2026),
]
EXTRA["Toyota"] = [
    ("Qualis", "", 2000, 2005), ("Innova", "1st gen", 2005, 2016), ("Innova Crysta", "", 2016, 2020), ("Innova Crysta", "facelift", 2020, 2026),
    ("Innova Hycross", "", 2022, 2026), ("Fortuner", "1st gen", 2009, 2015), ("Fortuner", "2nd gen", 2016, 2020),
    ("Fortuner", "facelift", 2020, 2026), ("Fortuner Legender", "", 2021, 2026), ("Glanza", "1st gen", 2019, 2022),
    ("Glanza", "2nd gen", 2022, 2026), ("Urban Cruiser", "", 2020, 2022), ("Urban Cruiser Hyryder", "", 2022, 2026),
    ("Taisor", "", 2024, 2026), ("Rumion", "", 2023, 2026), ("Etios", "", 2010, 2020), ("Etios Liva", "", 2011, 2020),
    ("Corolla", "E120", 2003, 2008), ("Corolla Altis", "E140", 2008, 2013), ("Camry", "XV40", 2006, 2011),
    ("Land Cruiser", "J200", 2008, 2021), ("Vellfire", "AH30", 2015, 2023), ("Vellfire", "AH40", 2023, 2026),
    ("Alphard", "AH30", 2015, 2023), ("Alphard", "AH40", 2023, 2026), ("Hilux", "AN120", 2016, 2026),
]
EXTRA["Honda"] = [
    ("City", "3rd gen", 2003, 2008), ("City", "5th gen", 2014, 2019), ("City", "6th gen", 2020, 2023), ("City", "6th gen facelift", 2023, 2026),
    ("Amaze", "1st gen", 2013, 2018), ("Amaze", "2nd gen", 2018, 2024), ("Amaze", "3rd gen", 2024, 2026),
    ("Jazz", "GE", 2009, 2013), ("Brio", "", 2011, 2019), ("WR-V", "1st gen", 2017, 2023), ("WR-V", "2nd gen", 2023, 2026),
    ("Elevate", "", 2023, 2026), ("Civic", "FD", 2006, 2011), ("Accord", "8th gen", 2008, 2013), ("Accord", "9th gen", 2013, 2017),
    ("CR-V", "4th gen", 2012, 2016), ("Mobilio", "", 2014, 2017), ("BR-V", "", 2016, 2020),
]
EXTRA["Renault"] = [
    ("Kwid", "1st gen", 2015, 2022), ("Kwid", "facelift", 2022, 2026), ("Triber", "", 2019, 2026), ("Kiger", "", 2021, 2026),
    ("Duster", "1st gen", 2012, 2019), ("Duster", "facelift", 2019, 2022), ("Duster", "3rd gen", 2025, 2026),
    ("Pulse", "", 2012, 2017), ("Scala", "", 2012, 2017), ("Fluence", "", 2011, 2017), ("Lodgy", "", 2015, 2019),
    ("Captur", "India", 2017, 2020), ("Koleos", "2nd gen", 2017, 2020),
]
EXTRA["Nissan"] = [
    ("Magnite", "", 2020, 2024), ("Magnite", "facelift", 2024, 2026), ("Micra", "K13", 2010, 2020), ("Sunny", "N17", 2011, 2020),
    ("Terrano", "", 2013, 2020), ("Evalia", "", 2012, 2020), ("350Z", "Z33", 2002, 2009), ("Skyline GT-R", "R34", 1999, 2002),
    ("X-Trail", "T32", 2015, 2021), ("Kicks", "India", 2019, 2020),
]
EXTRA["Datsun"] = [("GO", "", 2014, 2022), ("GO+", "", 2015, 2022), ("redi-GO", "", 2016, 2022)]
EXTRA["MG"] = [
    ("Hector", "", 2019, 2023), ("Hector", "facelift", 2023, 2026), ("Hector Plus", "", 2020, 2026), ("Astor", "", 2021, 2026),
    ("Gloster", "", 2020, 2026), ("ZS EV", "", 2020, 2022), ("ZS EV", "facelift", 2022, 2026), ("Comet EV", "", 2023, 2026),
    ("Windsor EV", "", 2024, 2026), ("Majestor", "", 2025, 2026), ("M9", "", 2025, 2026),
]
EXTRA["Skoda"] = [
    ("Kushaq", "", 2021, 2026), ("Slavia", "", 2022, 2026), ("Kylaq", "", 2024, 2026), ("Rapid", "", 2011, 2020),
    ("Octavia", "2nd gen", 2004, 2013), ("Octavia", "4th gen india", 2021, 2023), ("Superb", "B6", 2008, 2015), ("Superb", "B8", 2019, 2023),
    ("Fabia", "2nd gen", 2008, 2013), ("Laura", "", 2009, 2013), ("Yeti", "", 2010, 2017),
]
EXTRA["Volkswagen"] = [
    ("Taigun", "", 2021, 2026), ("Virtus", "", 2022, 2026), ("Vento", "", 2010, 2022), ("Polo", "6R", 2010, 2014),
    ("Polo", "6C", 2014, 2022), ("Ameo", "", 2016, 2020), ("Jetta", "A5", 2006, 2010), ("Passat", "B7", 2011, 2015),
    ("Tiguan", "AD1", 2017, 2023), ("Tiguan Allspace", "", 2021, 2023), ("Beetle", "A5", 2012, 2019),
]
EXTRA["Citroen"] = [
    ("C3", "India", 2022, 2026), ("C3 Aircross", "India", 2023, 2026), ("Basalt", "", 2024, 2026), ("eC3", "", 2023, 2026),
    ("C5 Aircross", "India", 2021, 2026),
]
EXTRA["Jeep"] = [("Compass", "facelift", 2021, 2026), ("Meridian", "", 2022, 2026)]
EXTRA["Force"] = [
    ("Gurkha", "1st gen", 2008, 2020), ("Gurkha", "2nd gen", 2024, 2026), ("Trax", "", 2000, 2026), ("Traveller", "", 2000, 2026),
    ("Urbania", "", 2023, 2026),
]
EXTRA["Chevrolet"] = [
    ("Beat", "", 2009, 2017), ("Spark", "1st gen india", 2007, 2012), ("Sail", "U-VA", 2012, 2017), ("Enjoy", "", 2013, 2017),
    ("Cruze", "India", 2009, 2016), ("Optra", "", 2003, 2012), ("Tavera", "", 2002, 2017), ("Captiva", "", 2008, 2017),
    ("Trailblazer", "India", 2012, 2017), ("Aveo U-VA", "", 2007, 2012),
    ("Corvette", "C5", 1997, 2004), ("Corvette", "C6", 2005, 2013), ("Corvette Z06", "C6", 2006, 2013), ("Corvette ZR1", "C6", 2009, 2013),
    ("Corvette Grand Sport", "C6", 2010, 2013), ("Corvette Z06", "C7", 2015, 2019), ("Corvette Grand Sport", "C7", 2017, 2019),
    ("Corvette ZR1", "C7", 2019, 2019), ("Corvette Grand Sport", "C8", 2024, 2026),
]
EXTRA["Ford"] = [
    ("Figo", "1st gen", 2010, 2015), ("Figo", "2nd gen", 2015, 2019), ("Aspire", "", 2015, 2021), ("Freestyle", "", 2018, 2021),
    ("Endeavour", "1st gen", 2003, 2015), ("Endeavour", "3rd gen", 2015, 2022), ("Fiesta Classic", "", 2007, 2012), ("Ikon", "", 2000, 2012),
    ("Mustang", "S197", 2005, 2014), ("GT", "1st gen", 2005, 2006),
]
EXTRA["Fiat"] = [("Linea", "", 2008, 2017), ("Punto", "Grande", 2009, 2018), ("Avventura", "", 2014, 2018), ("Palio", "", 2000, 2010)]
EXTRA["Mitsubishi"] = [("Pajero Sport", "2nd gen", 2012, 2020), ("Lancer", "CS", 2003, 2008), ("Montero", "3rd gen", 2000, 2006)]
EXTRA["Isuzu"] = [("D-Max V-Cross", "", 2016, 2026), ("MU-X", "", 2017, 2026), ("D-Max", "", 2012, 2026)]
EXTRA["BYD"] = [("Atto 3", "", 2022, 2026), ("Seal", "", 2023, 2026), ("eMAX 7", "", 2024, 2026), ("Sealion 7", "", 2025, 2026), ("Seal U", "", 2022, 2026)]
EXTRA["VinFast"] = [("VF 6", "", 2025, 2026), ("VF 7", "", 2025, 2026), ("VF 3", "", 2024, 2026), ("VF 8", "", 2022, 2026), ("VF 9", "", 2023, 2026)]
EXTRA["Hindustan"] = [("Ambassador", "", 2000, 2014), ("Contessa", "", 2000, 2002)]
EXTRA["Premier"] = [("Padmini", "", 2000, 2001)]
EXTRA["Bajaj"] = [("RE auto rickshaw", "", 2005, 2026, ["auto rickshaw", "tuk-tuk"]), ("Qute", "", 2018, 2026), ("Maxima", "", 2005, 2026)]
EXTRA["Piaggio"] = [("Ape", "", 2000, 2026, ["Ape auto rickshaw", "three-wheeler"])]
EXTRA["TVS"] = [("King", "", 2010, 2026, ["TVS King auto rickshaw"])]
EXTRA["Ashok Leyland"] = [("Dost", "", 2011, 2026), ("Bada Dost", "", 2013, 2026)]
EXTRA["Eicher"] = [("Pro", "", 2015, 2026)]

# ---------------------------------------------------------------- BMW (all lines)
EXTRA["BMW"] = [
    ("1 Series", "E87", 2004, 2013), ("1 Series Coupe", "E82", 2007, 2013), ("1 Series Convertible", "E88", 2008, 2013), ("1M", "E82", 2011, 2012),
    ("2 Series Convertible", "F23", 2014, 2021), ("2 Series Convertible", "G23", 2021, 2026), ("2 Series Gran Coupe", "F44", 2019, 2026),
    ("2 Series Gran Tourer", "F46", 2015, 2021), ("M240i", "G42", 2021, 2026),
    ("3 Series", "E46", 2000, 2006), ("3 Series Coupe", "E46", 2000, 2006), ("3 Series", "E90", 2005, 2011), ("3 Series Touring", "E91", 2005, 2012),
    ("3 Series Touring", "F31", 2012, 2019), ("3 Series Touring", "G21", 2019, 2026), ("3 Series", "F30 LCI", 2015, 2018),
    ("3 Series Gran Turismo", "F34", 2013, 2020), ("3 Series LWB", "G28", 2020, 2026),
    ("4 Series Convertible", "F33", 2013, 2020), ("4 Series Convertible", "G23", 2020, 2026), ("4 Series Gran Coupe", "F36", 2014, 2021),
    ("4 Series Gran Coupe", "G26", 2021, 2026), ("i4", "G26", 2021, 2026),
    ("5 Series", "E39", 2000, 2003), ("5 Series Touring", "E61", 2004, 2010), ("5 Series Touring", "F11", 2010, 2017),
    ("5 Series Gran Turismo", "F07", 2009, 2017), ("5 Series Touring", "G31", 2017, 2023), ("5 Series Touring", "G61", 2024, 2026),
    ("i5", "G60", 2023, 2026), ("5 Series", "G30 LCI", 2020, 2023),
    ("6 Series", "E63", 2003, 2010), ("6 Series Convertible", "E64", 2004, 2010), ("6 Series Gran Coupe", "F06", 2011, 2018),
    ("6 Series Gran Turismo", "G32", 2017, 2023),
    ("7 Series", "E65", 2001, 2008), ("7 Series", "F01", 2008, 2015), ("7 Series LWB", "G12", 2015, 2022), ("i7", "G70", 2022, 2026),
    ("8 Series Convertible", "G14", 2018, 2026), ("8 Series Gran Coupe", "G16", 2019, 2026),
    ("X1", "E84", 2009, 2015), ("iX1", "U11", 2022, 2026), ("X3", "E83", 2003, 2010), ("X3", "G45", 2024, 2026),
    ("iX3", "G08", 2020, 2025), ("iX3", "Neue Klasse NA0", 2025, 2026), ("X4", "F26", 2014, 2018), ("X4", "G02", 2018, 2026),
    ("X5", "E53", 2000, 2006), ("X5", "E70", 2006, 2013), ("X5 M", "F85", 2015, 2018), ("X5 M", "F95", 2019, 2026),
    ("X6", "E71", 2008, 2014), ("X6", "G06", 2019, 2026), ("X6 M", "F96", 2019, 2026), ("X3 M", "F97", 2019, 2026), ("X4 M", "F98", 2019, 2026),
    ("Z3", "E36/7", 1999, 2002), ("Z4", "E85", 2002, 2008), ("Z4", "E89", 2009, 2016),
    ("i3", "I01", 2013, 2022), ("i3", "I01 LCI", 2017, 2022), ("i8", "I12", 2014, 2020), ("i8 Roadster", "I15", 2018, 2020),
    ("M3", "E46", 2000, 2006), ("M3", "E90/E92", 2007, 2013), ("M3 Touring", "G81", 2022, 2026), ("M3 CS", "G80", 2023, 2026),
    ("M4 Convertible", "F83", 2014, 2020), ("M4 Convertible", "G83", 2021, 2026), ("M4 CSL", "G82", 2022, 2023),
    ("M5", "E39", 2000, 2003), ("M5", "E60", 2005, 2010), ("M5", "F10", 2011, 2016), ("M5", "G90", 2024, 2026), ("M5 Touring", "G99", 2024, 2026),
    ("M6", "E63", 2005, 2010), ("M6", "F12", 2012, 2018), ("M8 Coupe", "F92", 2019, 2026), ("M8 Gran Coupe", "F93", 2019, 2026),
    ("M135i", "F40", 2019, 2026), ("M340i", "G20", 2019, 2026), ("M550i", "G30", 2017, 2023), ("Alpina B7", "G12", 2016, 2022),
    ("Alpina XB7", "G07", 2021, 2026), ("Alpina B5", "G30", 2017, 2023),
]

# ---------------------------------------------------------------- Mercedes-Benz (all lines)
EXTRA["Mercedes-Benz"] = [
    ("A-Class", "W169", 2004, 2012), ("A-Class", "W177 facelift", 2022, 2026), ("A-Class Sedan", "V177", 2018, 2026),
    ("B-Class", "W245", 2005, 2011),
    ("C-Class", "W203", 2000, 2007), ("C-Class", "W204", 2007, 2014), ("C-Class Estate", "S205", 2014, 2021), ("C-Class Estate", "S206", 2021, 2026),
    ("C-Class Coupe", "C204", 2011, 2015), ("C-Class Coupe", "C205", 2015, 2023), ("C-Class Cabriolet", "A205", 2016, 2023),
    ("CLA", "C117", 2013, 2019), ("CLA Shooting Brake", "X117", 2015, 2019), ("CLA Shooting Brake", "X118", 2019, 2026), ("CLA", "C118 4th gen", 2025, 2026),
    ("CLK", "C209", 2002, 2009), ("CLS", "C219", 2004, 2010), ("CLS", "C257", 2018, 2023), ("CLS Shooting Brake", "X218", 2012, 2018),
    ("E-Class", "W211", 2002, 2009), ("E-Class Estate", "S212", 2009, 2016), ("E-Class Estate", "S213", 2016, 2023),
    ("E-Class Estate", "S214", 2023, 2026), ("E-Class Coupe", "C238", 2017, 2023), ("E-Class Cabriolet", "A238", 2017, 2023),
    ("E-Class", "W213 facelift", 2020, 2023),
    ("G-Class", "W463 classic", 2000, 2018), ("G-Class", "W463A", 2018, 2026), ("G 580 EQ", "W465", 2024, 2026),
    ("GLA", "X156", 2013, 2019), ("GLA", "H247 2nd gen", 2020, 2026), ("GLC Coupe", "C253", 2016, 2023), ("GLC Coupe", "C254", 2023, 2026),
    ("GLC", "X253 facelift", 2019, 2022),
    ("ML", "W164", 2005, 2011), ("M-Class", "W163", 2000, 2005), ("GLE", "W166", 2015, 2019), ("GLE Coupe", "C292", 2015, 2019),
    ("GLE Coupe", "C167", 2019, 2026), ("GLS", "X166", 2015, 2019),
    ("S-Class", "W220", 2000, 2005), ("S-Class", "W221", 2005, 2013), ("S-Class Coupe", "C217", 2014, 2021), ("S-Class Cabriolet", "A217", 2015, 2021),
    ("S-Class Maybach", "X222", 2015, 2020), ("Maybach EQS SUV", "X296", 2023, 2026),
    ("SL", "R230", 2001, 2011), ("SL", "R232", 2022, 2026), ("SLK", "R171", 2004, 2011), ("SLC", "R172", 2016, 2020), ("SLR McLaren", "", 2004, 2009),
    ("SL", "R129", 2000, 2002),
    ("EQC", "N293", 2019, 2023), ("EQE SUV", "X294", 2022, 2026), ("EQV", "", 2020, 2026), ("EQS SUV", "X296", 2022, 2026),
    ("V-Class", "W447", 2014, 2026), ("Vito", "W447", 2014, 2026), ("Sprinter", "W906", 2006, 2018), ("Sprinter", "W907", 2018, 2026),
    ("Metris", "W447", 2015, 2023), ("X-Class", "", 2017, 2020), ("Citan", "W415", 2012, 2021), ("Citan", "W420", 2021, 2026),
    ("190 E", "W201", 2000, 2000),
]
EXTRA["Mercedes-AMG"] = [
    ("C 63", "W204", 2008, 2014), ("C 63 Coupe", "C204", 2012, 2015), ("E 63", "W211", 2006, 2009), ("E 63", "W212", 2011, 2016),
    ("E 63 S Estate", "S213", 2017, 2023), ("CLS 63", "C257", 2018, 2023), ("G 63", "W463", 2012, 2018), ("G 63 6x6", "W463", 2013, 2015),
    ("A 45", "W176", 2013, 2018), ("A 45", "W177", 2019, 2026), ("CLA 45", "C117", 2013, 2019), ("CLA 45", "C118", 2019, 2026),
    ("GLA 45", "X156", 2015, 2019), ("GLA 45", "H247", 2020, 2026), ("GLC 63", "X253", 2016, 2022), ("GLC 63", "X254", 2023, 2026),
    ("GLE 63", "W167", 2020, 2026), ("GLS 63", "X167", 2020, 2026), ("S 63", "W222", 2013, 2020), ("S 63", "W223", 2021, 2026),
    ("GT", "C192", 2023, 2026), ("GT Roadster", "R190", 2017, 2021), ("GT R", "C190", 2017, 2021), ("GT R Pro", "C190", 2019, 2021),
    ("SL 63", "R231", 2012, 2020), ("CLK 63 Black Series", "C209", 2007, 2009), ("SLS AMG GT", "C197", 2013, 2014),
    ("E 53", "W213", 2019, 2023), ("EQE 53", "V295", 2022, 2026), ("EQS 53", "V297", 2022, 2026),
]
EXTRA["Maybach"] = [("57", "", 2002, 2012), ("62", "", 2002, 2012), ("Exelero", "", 2005, 2005)]

# ---------------------------------------------------------------- Supercars / hypercars / luxury
EXTRA["Ferrari"] = [
    ("360 Modena", "", 2000, 2005), ("F430", "", 2004, 2009), ("430 Scuderia", "", 2007, 2009), ("599 GTB Fiorano", "", 2006, 2012),
    ("612 Scaglietti", "", 2004, 2011), ("575M Maranello", "", 2002, 2006), ("California", "", 2008, 2014), ("458 Italia", "", 2009, 2015),
    ("458 Speciale", "", 2013, 2015), ("458 Spider", "", 2011, 2015), ("FF", "", 2011, 2016), ("Enzo", "", 2002, 2004),
    ("488 Spider", "", 2015, 2019), ("812 GTS", "", 2019, 2024), ("12Cilindri", "", 2024, 2026), ("12Cilindri Spider", "", 2025, 2026),
    ("296 GTS", "", 2022, 2026), ("Daytona SP3", "", 2021, 2024), ("SF90 Spider", "", 2020, 2026), ("F8 Spider", "", 2019, 2023),
    ("Roma Spider", "", 2023, 2026), ("849 Testarossa", "", 2025, 2026), ("Amalfi", "", 2025, 2026), ("F80", "", 2025, 2026),
    ("Monza SP1", "", 2019, 2021), ("Testarossa", "", 2000, 2000), ("360 Spider", "", 2000, 2005), ("F355", "", 2000, 2000),
]
EXTRA["Lamborghini"] = [
    ("Gallardo", "", 2003, 2013), ("Murcielago", "", 2001, 2010), ("Reventon", "", 2008, 2010), ("Aventador S", "LP740-4", 2017, 2022),
    ("Aventador Roadster", "", 2013, 2022), ("Aventador LP780-4 Ultimae", "", 2021, 2022), ("Huracan Evo", "LP640-4", 2019, 2024),
    ("Huracan Spyder", "", 2015, 2024), ("Huracan Performante", "LP640-4", 2017, 2019), ("Huracan Sterrato", "", 2023, 2024),
    ("Urus S", "", 2022, 2026), ("Urus SE", "", 2024, 2026), ("Sian", "", 2019, 2021), ("Centenario", "", 2016, 2017),
    ("Countach LPI 800-4", "", 2021, 2022), ("Sesto Elemento", "", 2010, 2012), ("Revuelto Spider", "", 2025, 2026), ("Gallardo Spyder", "", 2005, 2013),
    ("Diablo", "", 2000, 2001), ("Miura Concept", "", 2006, 2006),
]
EXTRA["McLaren"] = [
    ("650S", "", 2014, 2017), ("675LT", "", 2015, 2017), ("540C", "", 2015, 2021), ("570GT", "", 2016, 2021), ("625C", "", 2018, 2019),
    ("720S Spider", "", 2018, 2023), ("765LT Spider", "", 2021, 2022), ("750S Spider", "", 2023, 2026), ("Artura Spider", "", 2024, 2026),
    ("GTS", "", 2021, 2024), ("Elva", "", 2020, 2021), ("MP4-12C Spider", "", 2012, 2014), ("F1", "", 1998, 1998), ("GT", "", 2024, 2026),
    ("570S Spider", "", 2017, 2021), ("X-1", "", 2012, 2012),
]
EXTRA["Porsche"] = [
    ("911", "996", 1999, 2005), ("911", "997.1", 2004, 2008), ("911", "997.2", 2008, 2012), ("911", "991.2", 2016, 2019), ("911", "992.2", 2024, 2026),
    ("911 Turbo", "996", 2000, 2005), ("911 Turbo", "997.1", 2006, 2009), ("911 Turbo", "997.2", 2010, 2013), ("911 Turbo", "991.1", 2013, 2016),
    ("911 Turbo S", "991.2", 2016, 2019), ("911 GT3", "996", 2003, 2005), ("911 GT3", "997", 2006, 2011), ("911 GT3", "991.1", 2013, 2016),
    ("911 GT3 RS", "997", 2007, 2011), ("911 GT3 RS", "991.1", 2015, 2016), ("911 GT2 RS", "997", 2010, 2012), ("911 Targa", "991", 2014, 2019),
    ("911 Targa", "992", 2020, 2026), ("911 Dakar", "992", 2023, 2024), ("911 GT3 Touring", "992", 2022, 2026), ("911 S/T", "992", 2023, 2024),
    ("Carrera GT", "", 2004, 2006), ("Boxster", "986", 2000, 2004), ("Boxster", "987", 2005, 2012), ("Boxster", "981", 2012, 2016),
    ("Cayman", "987c", 2006, 2012), ("Cayman", "981c", 2013, 2016), ("Cayman GT4", "981c", 2015, 2016),
    ("Cayenne", "955", 2002, 2006), ("Cayenne", "957", 2007, 2010), ("Cayenne", "958.1", 2010, 2014), ("Cayenne Coupe", "e3", 2019, 2026),
    ("Cayenne Turbo GT", "e3", 2022, 2026), ("Macan", "Electric", 2024, 2026), ("Panamera", "970", 2009, 2016), ("Panamera", "976", 2024, 2026),
    ("Taycan Cross Turismo", "", 2021, 2026), ("Taycan Sport Turismo", "", 2021, 2026), ("Taycan", "facelift", 2025, 2026),
    ("959", "", 1987, 1988), ("Mission R", "", 2021, 2021),
]
EXTRA["Aston Martin"] = [
    ("DB9", "", 2004, 2016), ("DB11 Volante", "", 2018, 2023), ("DBS", "2007", 2007, 2012), ("DBS Superleggera Volante", "", 2019, 2023),
    ("V8 Vantage", "", 2005, 2017), ("V12 Vantage", "", 2009, 2018), ("V12 Vantage", "2022", 2022, 2024), ("Vanquish", "1st gen", 2001, 2007),
    ("Vanquish", "2nd gen", 2012, 2018), ("Vanquish S", "", 2017, 2018), ("Vanquish", "3rd gen", 2024, 2026), ("Rapide S", "", 2013, 2019),
    ("Rapide AMR", "", 2018, 2020), ("Virage", "", 2011, 2012), ("One-77", "", 2009, 2012), ("Vulcan", "", 2015, 2016),
    ("Valhalla", "", 2025, 2026), ("DB12 Volante", "", 2023, 2026), ("Vantage Roadster", "2025", 2025, 2026), ("Lagonda Taraf", "", 2015, 2016),
    ("DB7", "", 2000, 2004), ("Cygnet", "", 2011, 2013), ("Victor", "", 2020, 2020),
]
EXTRA["Bentley"] = [
    ("Continental GT", "1st gen", 2003, 2011), ("Continental GTC", "1st gen", 2006, 2011), ("Continental GTC", "2nd gen", 2011, 2018),
    ("Continental GTC", "3rd gen", 2019, 2026), ("Continental Flying Spur", "1st gen", 2005, 2013), ("Flying Spur", "2nd gen", 2013, 2019),
    ("Mulsanne", "", 2010, 2020), ("Arnage", "", 2000, 2009), ("Bacalar", "", 2020, 2021), ("Batur", "", 2024, 2026),
    ("Continental GT Speed", "3rd gen", 2021, 2026), ("Bentayga Speed", "", 2019, 2026), ("Continental Supersports", "", 2009, 2011),
]
EXTRA["Rolls-Royce"] = [
    ("Phantom", "VII", 2003, 2017), ("Phantom Drophead Coupe", "", 2007, 2016), ("Phantom Coupe", "", 2008, 2016), ("Phantom", "Series II", 2022, 2026),
    ("Boat Tail", "", 2021, 2023), ("Cullinan", "Series II", 2024, 2026), ("Ghost", "Series II", 2024, 2026), ("Silver Seraph", "", 2000, 2002),
    ("Corniche", "", 2000, 2002),
]
EXTRA["Bugatti"] = [
    ("Veyron", "16.4", 2005, 2011), ("Veyron Grand Sport", "", 2009, 2015), ("Veyron Super Sport", "", 2010, 2015), ("Chiron Super Sport", "", 2021, 2023),
    ("Chiron Pur Sport", "", 2020, 2023), ("Bolide", "", 2024, 2026), ("Centodieci", "", 2022, 2023), ("Tourbillon", "", 2026, 2026),
    ("La Voiture Noire", "", 2019, 2021),
]
EXTRA["Koenigsegg"] = [
    ("Agera R", "", 2011, 2015), ("Agera RS", "", 2015, 2018), ("CCX", "", 2006, 2010), ("CCR", "", 2004, 2006), ("Regera", "", 2015, 2022),
    ("Jesko", "", 2020, 2026), ("Jesko Absolut", "", 2020, 2026), ("Gemera", "", 2022, 2026), ("CC850", "", 2022, 2026), ("One:1", "", 2014, 2015),
]
EXTRA["Pagani"] = [
    ("Zonda", "", 2002, 2017), ("Zonda F", "", 2005, 2012), ("Huayra Roadster", "", 2017, 2019), ("Huayra BC", "", 2016, 2019),
    ("Huayra R", "", 2021, 2022), ("Utopia", "", 2022, 2026), ("Imola", "", 2020, 2021),
]
EXTRA["Rimac"] = [("Nevera", "", 2021, 2026), ("Concept One", "", 2013, 2018)]
EXTRA["Maserati"] = [
    ("GranTurismo", "1st gen", 2007, 2019), ("GranCabrio", "1st gen", 2010, 2019), ("GranCabrio", "Folgore", 2024, 2026),
    ("MC20 Cielo", "", 2023, 2026), ("GT2", "", 2025, 2026), ("Quattroporte", "M139", 2004, 2012), ("Grecale Folgore", "", 2023, 2026),
    ("MCPura", "", 2025, 2026), ("Coupe", "4200", 2002, 2007), ("MC12", "", 2004, 2005), ("Spyder", "4200", 2002, 2007),
]
EXTRA["Lotus"] = [
    ("Elise", "S2", 2001, 2011), ("Exige", "S2", 2004, 2011), ("Evora", "pre-facelift", 2009, 2014), ("Evora GT430", "", 2017, 2021),
    ("Emeya", "", 2024, 2026), ("Evija", "", 2022, 2026), ("Esprit", "V8", 2000, 2004), ("2-Eleven", "", 2007, 2011), ("Europa S", "", 2006, 2010),
    ("3-Eleven", "", 2016, 2020),
]
EXTRA["Dodge"] = [("Viper", "SRT-10", 2003, 2010), ("Viper", "2nd gen", 1996, 2002)]
EXTRA["Audi"] = [
    ("R8", "1st gen Type 42", 2007, 2015), ("TT", "8N", 2000, 2006), ("TT", "8J", 2006, 2014), ("TT", "8S", 2014, 2023),
    ("A3", "8P", 2003, 2012), ("A4", "B8", 2008, 2015), ("A4", "B7", 2005, 2008), ("A6", "C7", 2011, 2015), ("A6", "C6", 2004, 2011),
    ("RS6", "C6", 2008, 2010), ("RS6 Avant", "C7", 2013, 2018), ("RS3", "8V", 2015, 2020), ("RS4", "B8", 2012, 2015),
    ("RS4 Avant", "B9", 2018, 2025), ("Q7", "4L", 2005, 2015), ("Q7", "4M", 2015, 2019), ("Q5", "8R", 2008, 2017), ("Q3", "8U", 2011, 2018),
    ("S5", "B8", 2007, 2016), ("A8", "D3", 2002, 2010),
]
EXTRA["Lexus"] = [("LS", "4th gen", 2007, 2017), ("GS F", "", 2016, 2020), ("RX", "3rd gen", 2008, 2015), ("IS F", "", 2008, 2014)]
EXTRA["Jaguar"] = [("XJ", "X351", 2010, 2019), ("XK", "X150", 2006, 2014), ("F-Type SVR", "", 2016, 2024), ("XJ220", "", 1992, 1994), ("XFR-S", "", 2013, 2015)]
EXTRA["Land Rover"] = [("Range Rover", "L322", 2002, 2012), ("Defender", "classic", 2000, 2016), ("Range Rover Sport", "L320", 2005, 2013)]
EXTRA["Tesla"] = [("Model 3", "Highland", 2023, 2026), ("Model Y", "Juniper", 2025, 2026), ("Roadster", "1st gen", 2008, 2012), ("Model S", "Plaid", 2021, 2025)]
# Added after the eval/adapter runs (appended last so earlier label indices do not move): gaps found on the reel crops
LATE = {
    "Subaru": [("Forester", "6th gen SL", 2025, 2026), ("Outback", "7th gen", 2025, 2026)],
    "Toyota": [("Camry", "XV80", 2025, 2026), ("RAV4", "XA60", 2026, 2026), ("Land Cruiser", "J250", 2024, 2026), ("Corolla Cross", "2nd gen", 2026, 2026)],
    "Kia": [("K4", "", 2025, 2026), ("Sportage", "6th gen", 2026, 2026)],
    "Hyundai": [("Palisade", "2nd gen", 2026, 2026)],
    "Nissan": [("Kicks", "2nd gen", 2025, 2026), ("Rogue", "4th gen", 2026, 2026)],
    "Honda": [("CR-V", "7th gen", 2026, 2026)],
    "Jeep": [("Compass", "2nd gen", 2026, 2026)],
    "Chevrolet": [("Equinox EV", "", 2024, 2026)],
}
